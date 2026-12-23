<?php
// MIT License
// Copyright (c) 2026 FOG Project
//
// Writes spec/fixtures/webhook-vectors.json with the server's own signer, so
// every client is checked against the code that signs.
//
// php spec/tools/make-webhook-vectors.php <fogproject>/packages/web/src/Webhook/Signer.php

if (2 !== $argc) {
    fwrite(STDERR, "usage: make-webhook-vectors.php <path to Signer.php>\n");
    exit(2);
}
require $argv[1];

use FOG\Webhook\Signer;

$cases = [
    [
        'name' => 'one signature',
        'secrets' => ['test-secret-current'],
        'timestamp' => 1800000000,
        'delivery' => '0f8fad5b-d9cb-469f-a165-70867728950e',
        'body' => '{"id":"0f8fad5b-d9cb-469f-a165-70867728950e","type":"host.created","apiVersion":"v2",'
            . '"occurredAt":"2027-01-15T08:00:00Z","data":{"hostId":5}}',
    ],
    [
        'name' => 'rotation, two signatures',
        'secrets' => ['test-secret-new', 'test-secret-old'],
        'timestamp' => 1800000300,
        'delivery' => '7c9e6679-7425-40de-944b-e07fc1f90ae7',
        'body' => '{"id":"7c9e6679-7425-40de-944b-e07fc1f90ae7","type":"task.completed","apiVersion":"v2",'
            . '"occurredAt":"2027-01-15T08:05:00Z","data":{"taskId":12,"hostId":5,"typeId":1,"stateId":4}}',
    ],
    [
        'name' => 'non-ASCII body and spacing kept',
        'secrets' => ['test-secret-current'],
        'timestamp' => 1800000600,
        'delivery' => 'a3bb189e-8bf9-3888-9912-ace4e6543002',
        'body' => "{\"id\": \"a3bb189e-8bf9-3888-9912-ace4e6543002\", \"type\": \"host.updated\", \"apiVersion\": \"v2\",\n"
            . " \"occurredAt\": \"2027-01-15T08:10:00Z\", \"data\": {\"hostId\": 5, \"fields\": [\"description\"], \"description\": \"Caf\u{e9} \u{2713} a/b\"}}",
    ],
    [
        'name' => 'body bytes that are not UTF-8',
        'secrets' => ['test-secret-current'],
        'timestamp' => 1800000900,
        'delivery' => '5b0a1c52-2d41-4c0e-8a1f-3c6b0f2a9d11',
        'body' => "{\"id\":\"5b0a1c52-2d41-4c0e-8a1f-3c6b0f2a9d11\",\"type\":\"host.updated\",\"apiVersion\":\"v2\","
            . "\"occurredAt\":\"2027-01-15T08:15:00Z\",\"data\":{\"hostId\":5,\"fields\":[\"description\"],\"description\":\"\xff\xfe\"}}",
    ],
];

$vectors = [];
foreach ($cases as $case) {
    $case['signature'] = Signer::header(
        $case['secrets'],
        $case['timestamp'],
        $case['delivery'],
        $case['body']
    );
    // JSON cannot hold bytes that are not text.
    if (1 !== preg_match('//u', $case['body'])) {
        $case['bodyBase64'] = base64_encode($case['body']);
        unset($case['body']);
    }
    $vectors[] = $case;
}

file_put_contents(
    __DIR__ . '/../fixtures/webhook-vectors.json',
    json_encode($vectors, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE) . "\n"
);
