// The one place fog-sdk authenticates.
//
// AutoRest cannot emit a credential step for FOG: it knows three security
// schemes, all Azure's, and does not support AND-ed requirements. So Module.cs
// builds a pipeline with no auth and a freshly generated module 401s on every
// call.
//
// Module.cs declares AfterCreatePipeline as a partial method for exactly this.
// It receives the pipeline by reference on EVERY cmdlet invocation, so one
// SendAsyncStep prepended here carries auth for the whole module without
// appearing in any cmdlet's parameters.
//
// Chosen over $PSDefaultParameterValues['*:HttpPipelinePrepend'], which works
// but is session-global state a user can clear, leaks the mechanism into the
// public surface, and misses the exported cmdlets that have no pipeline
// parameter at all.
//
// Verified on a probe against the pinned generator before being written here:
// the hook fires on an ordinary cmdlet call with no -HttpPipelinePrepend
// argument, and the step can rewrite the request host. See
// spec/generators/README.md.

using System;
using System.Collections.Generic;
using System.Linq;
using System.Net.Http;
using System.Threading.Tasks;
using FogSdk.Runtime.Json;

namespace FogSdk
{
    public partial class Module
    {
        // Runs one time, when the module loads and before the first request. The
        // generated pipelines follow a redirect to any host. FogRedirect.cs does it
        // for both of them, on the same host only.
        partial void CustomInit()
        {
            _handler.AllowAutoRedirect = false;
            _pipeline = new FogSdk.Runtime.HttpPipeline(new FogSdk.Runtime.HttpClientFactory(
                new HttpClient(new HttpClientHandler { AllowAutoRedirect = false })));
        }

        partial void AfterCreatePipeline(
            System.Management.Automation.InvocationInfo invocationInfo,
            ref FogSdk.Runtime.HttpPipeline pipeline)
        {
            pipeline.Prepend(new FogSdk.Runtime.SendAsyncStep(
                async (request, callback, next) =>
                {
                    if (!FogConnection.IsConnected)
                    {
                        // Fail here rather than let the request go to the host
                        // baked in from servers[0].url, which belongs to
                        // whichever server the document was generated from and
                        // is never the caller's. A 401 or a DNS failure
                        // against a stranger's hostname is a far worse error
                        // message than this one.
                        throw new InvalidOperationException(
                            "Not connected to a FOG server. Run Connect-FgServer first.");
                    }

                    // The base URL is compiled in at 989 call sites and there
                    // is no -BaseUri to override it. Rewriting the host here is
                    // what makes the package server-agnostic, and why
                    // generating from a live server is an inspection tool
                    // rather than a release path.
                    var server = FogConnection.Server;
                    var b = new UriBuilder(request.RequestUri)
                    {
                        Scheme = server.Scheme,
                        Host = server.Host,
                        Port = server.IsDefaultPort ? -1 : server.Port,
                    };

                    // The compiled paths start with /fog/api/v1. A path in
                    // the server URL is another webroot, so it replaces /fog.
                    var webroot = server.AbsolutePath.TrimEnd('/');
                    if (webroot.Length > 0 && b.Path.StartsWith("/fog/", StringComparison.Ordinal))
                    {
                        b.Path = webroot + b.Path.Substring("/fog".Length);
                    }
                    var isToken = b.Path.EndsWith("/api/v1/oauth/token", StringComparison.Ordinal);
                    // For FogMask, when the answer is an error.
                    string sentToken = null;
                    var sentBody = request.Content == null ? null : await request.Content.ReadAsStringAsync();
                    if (request.Content != null
                        && (isToken || b.Path.EndsWith("/api/v1/unisearch", StringComparison.Ordinal)))
                    {
                        request.Content = await AsForm(request.Content);
                    }
                    request.RequestUri = b.Uri;

                    // Bearer goes on the wire RAW. The legacy fog-api-token and
                    // fog-user-token headers are base64; bearer is not, and a
                    // server-side test pins that distinction because hex is
                    // itself valid base64 and the two would otherwise be
                    // indistinguishable.
                    //
                    // Bearer also short-circuits server-side: once presented it
                    // decides the request and the legacy headers are never
                    // consulted. So nothing else is added here -- sending both
                    // would be dead weight that only widens exposure.
                    // The token route takes the credentials of a client in the
                    // form, and only when there is no Authorization header.
                    if (!isToken)
                    {
                        FogConnection.UseToken(token =>
                        {
                            sentToken = token;
                            request.Headers.TryAddWithoutValidation("Authorization", "Bearer " + token);
                        });
                    }

                    var response = await next.SendAsync(request, callback);

                    // An error of the generated runtime keeps a copy of this
                    // request, and $Error shows it. So the token does not stay
                    // on it, and the body does not: it can have a password or
                    // the secret of an OAuth client.
                    if (response.RequestMessage != null)
                    {
                        response.RequestMessage.Headers.Remove("Authorization");
                        response.RequestMessage.Content = null;
                    }

                    // An error answer is a PowerShell error, never output. The
                    // retries are below this step, so this is the last answer.
                    if ((int)response.StatusCode >= 400)
                    {
                        using (response)
                        {
                            throw await FogApiException.From(response, sentToken, sentBody);
                        }
                    }
                    return response;
                }));
        }

        // The generator writes JSON only. See spec/generators/autorest-readme.md.
        private static async Task<HttpContent> AsForm(HttpContent json)
        {
            var body = (JsonObject)JsonNode.Parse(await json.ReadAsStringAsync());
            return new FormUrlEncodedContent(
                body.Keys.Select(key => new KeyValuePair<string, string>(key, body[key].ToString())));
        }
    }
}
