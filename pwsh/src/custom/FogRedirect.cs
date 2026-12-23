// Follows a redirect of the FOG server, only on the host that the script connected to.
//
// The handler of .NET follows one to any host, and sends the body of the request
// there: a password of a host, or the secret of an OAuth client. So CustomInit in
// ModuleCustom.cs turns that off, and RetrySafely sends each request through here.
//
// - The host must be the same, and https never becomes http. The default ports of
//   http and https count as the same host, so http can still become https. Any
//   other port is another host.
// - The rest is what the handler does: the statuses, the change to a GET, and no
//   token on the second request.

using System;
using System.Net.Http;
using System.Threading.Tasks;
using FogSdk.Runtime;

namespace FogSdk
{
    internal static class FogRedirect
    {
        // The limit of the handler.
        private const int MaxRedirects = 50;

        internal static async Task<HttpResponseMessage> Send(HttpRequestMessage request, IEventListener callback, ISendAsync next)
        {
            for (var left = MaxRedirects; ; left--)
            {
                // A request can be sent only one time.
                var copy = await request.CloneWithContent();
                var response = await next.SendAsync(request, callback);
                var target = Target(copy.RequestUri, response);
                if (target == null || left == 0)
                {
                    return response;
                }
                using (response)
                {
                    if (!IsSameHost(copy.RequestUri, target))
                    {
                        throw FogApiException.Redirected(response, copy, target);
                    }
                    var method = Method((int)response.StatusCode, copy.Method);
                    if (method != copy.Method)
                    {
                        copy.Method = method;
                        copy.Content = null;
                    }
                }
                copy.Headers.Remove("Authorization");
                copy.RequestUri = target;
                request = copy;
            }
        }

        private static Uri Target(Uri from, HttpResponseMessage response)
        {
            switch ((int)response.StatusCode)
            {
                case 300:
                case 301:
                case 302:
                case 303:
                case 307:
                case 308:
                    // From the text, because Linux reads a path as the address of a file.
                    return Uri.TryCreate(from, response.Headers.Location?.OriginalString, out var target) ? target : null;
                default:
                    return null;
            }
        }

        private static bool IsSameHost(Uri from, Uri to) =>
            (to.Scheme == Uri.UriSchemeHttps || (to.Scheme == Uri.UriSchemeHttp && from.Scheme == Uri.UriSchemeHttp))
            && string.Equals(from.IdnHost, to.IdnHost, StringComparison.OrdinalIgnoreCase)
            && (from.Port == to.Port || (from.IsDefaultPort && to.IsDefaultPort));

        private static HttpMethod Method(int status, HttpMethod method)
        {
            var isGet = status == 303
                ? method != HttpMethod.Head
                : status <= 302 && method == HttpMethod.Post;
            return isGet ? HttpMethod.Get : method;
        }
    }
}
