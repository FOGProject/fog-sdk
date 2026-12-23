// An error answer of the server, as a PowerShell error.
//
// The v1 document describes the body of each error answer, and the generator
// writes every described answer to the output. A script then saw a 404 as a
// result. So the step in ModuleCustom.cs throws this exception for every status
// of 400 and up, before the generated code sees the answer.
//
// The type below it is the one the generator uses for an answer that is not
// described. Every generated command catches that type and calls WriteError, so
// the error is non-terminating, and -ErrorAction Stop throws it.

using System;
using System.Collections.Generic;
using System.Management.Automation;
using System.Net.Http;
using System.Text;
using System.Threading.Tasks;
using FogSdk.Runtime.Json;

namespace FogSdk
{
    /// <summary>One field that the server refused.</summary>
    public class FogFieldError
    {
        public string Field { get; internal set; }
        public string Code { get; internal set; }
        public string Message { get; internal set; }

        public override string ToString() => $"{Field}: {Message ?? Code}";
    }

    /// <summary>An answer of the FOG server with a status of 400 or more, or a redirect to another server.</summary>
    public class FogApiException : FogSdk.Runtime.UndeclaredResponseException
    {
        /// <summary>The HTTP status, as a number.</summary>
        public int Status => (int)StatusCode;

        /// <summary>The text of the server, or null when it sent none.</summary>
        public string Detail { get; private set; }

        /// <summary>The fields that a validation error names.</summary>
        public FogFieldError[] Errors { get; private set; } = new FogFieldError[0];

        /// <summary>The fields of the answer that the document does not name, with no secret in them.</summary>
        public IDictionary<string, object> AdditionalProperties { get; private set; } = new Dictionary<string, object>();

        /// <summary>The Retry-After header, or null.</summary>
        public string RetryAfter { get; private set; }

        private FogApiException(HttpResponseMessage bare) : base(bare)
        {
            // The headers of the answer can hold a session cookie.
            ResponseHeaders = null;
            ResponseBody = null;
        }

        // The base class keeps a copy of the request, with its Authorization header.
        // So it gets one that has only the method and the address.
        private static FogApiException Bare(HttpResponseMessage response, HttpRequestMessage sent) =>
            new FogApiException(new HttpResponseMessage(response.StatusCode)
            {
                Content = new StringContent("{}"),
                RequestMessage = new HttpRequestMessage(sent.Method, sent.RequestUri.GetLeftPart(UriPartial.Path)),
            });

        /// <summary>A redirect that FogRedirect does not follow.</summary>
        internal static FogApiException Redirected(HttpResponseMessage response, HttpRequestMessage sent, Uri target)
        {
            // Without the path, the query and a name with a password in the address.
            var server = target.GetComponents(UriComponents.SchemeAndServer, UriFormat.UriEscaped);
            var error = Bare(response, sent);
            error.Code = "RedirectRefused";
            error.message = $"The FOG server answered {error.Status} with a redirect to {server}, which is another server "
                + "or not encrypted. Nothing was sent there. To use it, connect to it with Connect-FgServer.";
            return error;
        }

        /// <param name="response">The answer.</param>
        /// <param name="token">The token of the request, or null.</param>
        /// <param name="sent">The JSON or the form that the request sent, or null.</param>
        internal static async Task<FogApiException> From(HttpResponseMessage response, string token, string sent)
        {
            var error = Bare(response, response.RequestMessage);
            error.RetryAfter = response.Headers.RetryAfter?.ToString();
            if (response.Headers.TryGetValues("FOG-Request-Id", out var ids))
            {
                error.RequestId = string.Join(",", ids);
            }

            JsonObject body = null;
            try
            {
                body = JsonNode.Parse(await response.Content.ReadAsStringAsync()) as JsonObject;
            }
            catch (Exception problem) when (!(problem is OperationCanceledException))
            {
                // No body, or one that is not JSON, such as the page of a proxy.
            }
            if (body != null)
            {
                error.Code = body.StringProperty("code") ?? error.Code;
                try
                {
                    var mask = new FogMask(token, sent);
                    // `error` is the key from before the problem document. The agent
                    // routes answer with `reason`, and OAuth with error_description.
                    error.Detail = mask.Text(body.StringProperty("detail") ?? body.StringProperty("error_description")
                        ?? body.StringProperty("error") ?? body.StringProperty("reason") ?? body.StringProperty("title"));
                    error.Errors = ReadFields(body.PropertyT<JsonArray>("errors"), mask.Text);
                    error.AdditionalProperties = mask.Fields(
                        ((FogSdk.Runtime.IAssociativeArray<object>)FogSdk.Models.Problem.FromJson(body)).AdditionalProperties);
                }
                catch (Exception)
                {
                    // The status and the code only, because the text could hold a secret.
                    error.Detail = null;
                    error.Errors = ReadFields(body.PropertyT<JsonArray>("errors"), _ => null);
                }
            }

            var text = new StringBuilder($"The FOG server answered {error.Status} ({error.Code})");
            text.Append(error.Detail == null ? "." : ": " + error.Detail);
            foreach (var field in error.Errors)
            {
                text.Append(Environment.NewLine).Append("  ").Append(field);
            }
            error.message = text.ToString();
            return error;
        }

        private static FogFieldError[] ReadFields(JsonArray fields, Func<string, string> mask)
        {
            var found = new List<FogFieldError>();
            if (fields == null)
            {
                return found.ToArray();
            }
            foreach (var one in fields)
            {
                if (one is JsonObject field)
                {
                    found.Add(new FogFieldError
                    {
                        Field = field.StringProperty("field"),
                        Code = field.StringProperty("code"),
                        Message = mask(field.StringProperty("message")),
                    });
                }
            }
            return found.ToArray();
        }

        /// <summary>
        /// Gives the record of one of these errors its id, the code of the server,
        /// and its category. The generated runtime calls this for each error;
        /// Set-FogApiErrorRecord in the builders puts the call there.
        /// </summary>
        internal static ErrorRecord Describe(ErrorRecord record) =>
            record.Exception is FogApiException error
                ? new ErrorRecord(error, error.Code, Category(error.Status), record.TargetObject) { ErrorDetails = record.ErrorDetails }
                : record;

        private static ErrorCategory Category(int status)
        {
            switch (status)
            {
                case 400:
                case 422: return ErrorCategory.InvalidData;
                case 401: return ErrorCategory.AuthenticationError;
                case 403: return ErrorCategory.PermissionDenied;
                case 404: return ErrorCategory.ObjectNotFound;
                case 409:
                case 412: return ErrorCategory.ResourceExists;
                case 429: return ErrorCategory.LimitsExceeded;
                case 408:
                case 504: return ErrorCategory.OperationTimeout;
                case 502:
                case 503: return ErrorCategory.ResourceUnavailable;
                default: return ErrorCategory.InvalidOperation;
            }
        }
    }
}
