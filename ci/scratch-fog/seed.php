<?php
/**
 * Creates the credentials of the scratch FOG, through FOG's own classes, so
 * that the audit rows are written. Prints KEY=value lines on stdout. Run by
 * `up` inside the web container. It refuses to run anywhere else: only the
 * scratch image has the marker file.
 *
 * MIT License. Copyright (c) FOG Project.
 *
 * Usage: php seed.php <requests per minute for one token>
 */

use FOG\Items\APIToken;
use FOG\Items\OAuthClient;
use FOG\Items\RoleUserAssociation;
use FOG\Items\User;

if ('cli' !== PHP_SAPI) {
    exit(1);
}
if (!is_file('/etc/fog-scratch')) {
    fwrite(STDERR, "seed: this is not the scratch FOG container\n");
    exit(1);
}
ini_set('display_errors', 'stderr');
$rate = (int)($argv[1] ?? 0);

require '/var/www/html/fog/commons/base.inc.php';

$fail = function ($what) {
    fwrite(STDERR, "seed: $what\n");
    exit(1);
};

// The administrator the schema creates is the acting user of every row.
$admin = (new User())->set('name', 'fog')->load('name');
if (!$admin->isValid()) {
    $fail('the administrator account is missing');
}
$property = new ReflectionProperty(\FOG\Base\FOGBase::class, 'FOGUser');
$property->setAccessible(true);
$property->setValue(null, $admin);
$GLOBALS['currentUser'] = $admin;

\FOG\Base\FOGBase::setSetting('FOG_API_ENABLED', '1');
\FOG\Base\FOGBase::setSetting('FOG_API_RATE_LIMIT_ENABLED', '1');
\FOG\Base\FOGBase::setSetting('FOG_API_RATE_LIMIT_PER_MINUTE', (string)$rate);

$token = APIToken::generate($admin->get('id'), 'sdk-live-test');
if (!is_string($token) || 0 !== strpos($token, APIToken::PREFIX)) {
    $fail('no API token: ' . var_export($token, true));
}

// An OAuth client must belong to an API-only user. Role 1 is Administrator.
$user = (new User())
    ->set('name', 'sdk-client')
    ->set('password', bin2hex(random_bytes(24)))
    ->set('api', '1')
    ->set('apionly', '1');
if (!$user->save() || !$user->get('id')) {
    $fail('could not create the API-only user');
}
$role = (new RoleUserAssociation())
    ->set('roleID', 1)
    ->set('userID', $user->get('id'));
if (!$role->save()) {
    $fail('could not give the API-only user a role');
}
$client = OAuthClient::create(
    $user->get('id'),
    'sdk-live-test',
    ['host.view', 'host.create', 'host.edit', 'host.delete'],
    $admin->get('id')
);
if (!is_array($client)) {
    $fail('no OAuth client: ' . var_export($client, true));
}

fwrite(STDOUT, "FOG_TOKEN=$token\n");
fwrite(STDOUT, "FOG_OAUTH_CLIENT_ID={$client['clientID']}\n");
fwrite(STDOUT, "FOG_OAUTH_CLIENT_SECRET={$client['secret']}\n");
