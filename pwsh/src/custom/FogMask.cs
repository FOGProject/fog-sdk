// Keeps secrets out of the text of a server in an error.
//
// A server can repeat a part of the request there, and Get-Error shows every
// field. So this takes out the token, each value that the request sent in a field
// with the name of a secret, and each value that has such a name in the answer.
// The spellings are the ones of CL-11 in docs/v2-client-contract.md.

using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using FogSdk.Runtime.Json;

namespace FogSdk
{
    internal sealed class FogMask
    {
        private const string Hidden = "[redacted]";

        // A shorter secret, such as the password "a", is hidden only where it stands
        // alone. Inside the words of a sentence it says nothing.
        private const int Shortest = 4;

        // Not bypassbitlocker, keysequence or snapin.
        private static readonly Regex SecretName = new Regex(
            "(?<!by)pass|pwd|secret|token|credential|cookie|authorization|assertion|^key$|(api|private|product|session|license)[-_ ]?key|^pin$|tls[-_ ]?pin",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

        private readonly HashSet<string> secrets = new HashSet<string>(StringComparer.Ordinal);
        private readonly Regex pattern;

        /// <param name="token">The token of the request, or null.</param>
        /// <param name="body">The JSON or the form that the request sent, or null.</param>
        internal FogMask(string token, string body)
        {
            if (!string.IsNullOrEmpty(token)) { secrets.Add(token); }
            if (!string.IsNullOrEmpty(body))
            {
                JsonNode json = null;
                try { json = JsonNode.Parse(body); } catch (Exception) { /* It is a form. */ }
                if (json is JsonObject || json is JsonArray) { Collect(json, false); } else { CollectForm(body); }
            }
            // The longest first, because one secret can hold another.
            var spelled = secrets.OrderByDescending(one => one.Length).Select(Spell).ToArray();
            pattern = spelled.Length == 0 ? null : new Regex(string.Join("|", spelled), RegexOptions.CultureInvariant);
        }

        /// <summary>
        /// The body of a request as text, or null. A file is not read: it can be
        /// large, and no command of this module sends one.
        /// </summary>
        internal static async Task<string> BodyOf(HttpContent content)
        {
            var type = content?.Headers.ContentType?.MediaType ?? "";
            var isText = type.EndsWith("json", StringComparison.OrdinalIgnoreCase)
                || type.Equals("application/x-www-form-urlencoded", StringComparison.OrdinalIgnoreCase);
            return isText ? await content.ReadAsStringAsync() : null;
        }

        private void Collect(JsonNode node, bool isSecret)
        {
            switch ((object)node)
            {
                case JsonObject members:
                    foreach (var name in members.Keys) { Collect(members[name], isSecret || SecretName.IsMatch(name)); }
                    break;
                case JsonArray items:
                    foreach (var item in items) { Collect(item, isSecret); }
                    break;
                case JsonString _:
                case JsonNumber _:
                    var text = node.ToString();
                    if (isSecret && text.Length > 0) { secrets.Add(text); }
                    break;
            }
        }

        private void CollectForm(string body)
        {
            foreach (var pair in body.Split('&'))
            {
                var at = pair.IndexOf('=');
                if (at < 0 || at == pair.Length - 1) { continue; }
                if (SecretName.IsMatch(WebUtility.UrlDecode(pair.Substring(0, at))))
                {
                    secrets.Add(WebUtility.UrlDecode(pair.Substring(at + 1)));
                }
            }
        }

        // Every way to write a secret: each character as it is, in JSON, or in an address.
        private static string Spell(string secret)
        {
            var result = new StringBuilder();
            for (var i = 0; i < secret.Length; i++)
            {
                var one = char.IsSurrogatePair(secret, i) ? secret.Substring(i++, 2) : secret.Substring(i, 1);
                var json = string.Concat(one.Select(unit => $"\\\\u{(int)unit:x4}"));
                var percent = string.Concat(Encoding.UTF8.GetBytes(one).Select(unit => $"%{unit:x2}"));
                // The escaped forms come first, so "\\" is read as one character, not two.
                var forms = new List<string> { $"(?i:{json}|{percent})" };
                var at = "\"\\/'\b\f\n\r\t".IndexOf(one, StringComparison.Ordinal);
                if (at >= 0) { forms.Add("\\\\" + Regex.Escape("\"\\/'bfnrt".Substring(at, 1))); }
                forms.Add(Regex.Escape(one));
                if (one == " ") { forms.Add("\\+"); }
                result.Append("(?:").Append(string.Join("|", forms)).Append(")");
            }
            return secret.Length < Shortest ? $"(?<![\\p{{L}}\\p{{N}}]){result}(?![\\p{{L}}\\p{{N}}])" : result.ToString();
        }

        /// <summary>The text with no secret in it.</summary>
        internal string Text(string text) => pattern == null || text == null ? text : pattern.Replace(text, Hidden);

        internal Dictionary<string, object> Fields(IEnumerable<KeyValuePair<string, object>> fields)
        {
            var result = new Dictionary<string, object>();
            foreach (var one in fields)
            {
                result[Text(one.Key)] = one.Value != null && SecretName.IsMatch(one.Key) ? Hidden : Value(one.Value);
            }
            return result;
        }

        private object Value(object value)
        {
            switch (value)
            {
                case string text: return Text(text);
                case IDictionary<string, object> fields: return Fields(fields);
                case object[] items: return items.Select(Value).ToArray();
                case IFormattable number when secrets.Contains(number.ToString(null, CultureInfo.InvariantCulture)): return Hidden;
                default: return value;
            }
        }
    }
}
