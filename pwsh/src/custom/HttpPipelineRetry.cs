// The one retry step of the module. It takes the place of the generated steps
// Retry429 and RetryError; Set-FogApiSafeRetry in the builders puts it there.
//
// - A POST or a PATCH is sent again only on 429 and 503. A 502 or a 504 can
//   arrive after FOG did the work, so a create or a task start could run twice.
//   FOG answers 503 when a retry is safe (ADR 0001).
// - It is not sent again when a redirect was followed. The status is then the one
//   of another request, and says nothing about the write.
// - The wait and its limits are the ones of the v2 clients (RT-2 and RT-3 in
//   docs/v2-client-contract.md).
//
// Every other method keeps the statuses of the generated steps. The counts are
// theirs too, but a 429 with a Retry-After has a limit here and had none there.
// PS_HTTP_MAX_RETRIES and PS_HTTP_MAX_RETRIES_FOR_429 change the counts.

using System;
using System.Net;
using System.Net.Http;
using System.Threading.Tasks;

namespace FogSdk.Runtime
{
    public partial class HttpPipeline
    {
        /// <summary>Above this, the module does not wait and gives the answer.</summary>
        private static readonly TimeSpan MaxRetryAfter = TimeSpan.FromSeconds(120);

        private static readonly Random Jitter = new Random();

        public async Task<HttpResponseMessage> RetrySafely(HttpRequestMessage request, IEventListener callback, ISendAsync next)
        {
            // A 429 with a Retry-After has a count of its own. Without the variable
            // it is the same number as the other one.
            var othersLeft = RetryCount("PS_HTTP_MAX_RETRIES", DefaultMaxRetry);
            var throttledLeft = RetryCount("PS_HTTP_MAX_RETRIES_FOR_429", othersLeft);

            // A redirect changes the request itself, so its method and address are
            // kept before it is sent.
            var copy = await request.CloneWithContent();
            var isWrite = copy.Method.Method == "POST" || copy.Method.Method == "PATCH";

            for (var attempt = 0; ; attempt++)
            {
                var response = await FogRedirect.Send(request, callback, next);
                var status = (int)response.StatusCode;
                if (!(status == 408 || status == 429 || (status >= 500 && status != 501 && status != 505)))
                {
                    return response;
                }
                if (isWrite && ((status != 429 && status != 503) || WasRedirected(copy, response.RequestMessage)))
                {
                    return response;
                }

                var wait = Backoff(attempt);
                var retryAfter = response.Headers.RetryAfter;
                if (retryAfter != null && (status == 429 || status == 503))
                {
                    var asked = retryAfter.Delta ?? retryAfter.Date - DateTimeOffset.UtcNow ?? TimeSpan.Zero;
                    if (asked > MaxRetryAfter)
                    {
                        return response;
                    }
                    // Zero, or a date in the past, is no time to wait for.
                    if (asked > TimeSpan.Zero)
                    {
                        wait = asked;
                    }
                }
                if ((status == 429 && retryAfter != null ? throttledLeft-- : othersLeft--) <= 0)
                {
                    return response;
                }

                await callback.Signal("Debug", $"Sending the request again in {wait.TotalSeconds:0.0} s, after status {status}.");
                await Task.Delay(wait, callback.Token);
                response.Dispose();
                request = await copy.CloneWithContent();
            }
        }

        private static bool WasRedirected(HttpRequestMessage sent, HttpRequestMessage answered) =>
            answered != null && (answered.Method != sent.Method || answered.RequestUri != sent.RequestUri);

        private static TimeSpan Backoff(int attempt)
        {
            double random;
            lock (Jitter)
            {
                random = Jitter.NextDouble();
            }
            return TimeSpan.FromSeconds(Math.Min(0.5 * Math.Pow(2, Math.Min(attempt, 32)), 8) * (1 - 0.25 * random));
        }

        // The generated steps read these two names, and the second one wins.
        private static int RetryCount(string name, int byDefault)
        {
            foreach (var one in new[] { "AZURE_" + name, name })
            {
                if (int.TryParse(Environment.GetEnvironmentVariable(one), out var count))
                {
                    return count;
                }
            }
            return byDefault;
        }
    }
}
