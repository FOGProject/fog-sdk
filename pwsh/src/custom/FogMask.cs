// Keeps secrets out of the fields of an error that the document does not name.
//
// A server can repeat a part of the request there, and Get-Error shows every
// field. So this takes out the token, each value that the request sent in a field
// with the name of a secret, and each value that has such a name in the answer.

using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text.RegularExpressions;
using FogSdk.Runtime.Json;

namespace FogSdk
{
    internal sealed class FogMask
    {
        private const string Hidden = "[redacted]";

        // Not bypassbitlocker, keysequence or snapin.
        private static readonly Regex SecretName = new Regex(
            "(?<!by)pass|pwd|secret|token|credential|cookie|authorization|^key$|(api|private|product|session|license)[-_ ]?key|^pin$|tls[-_ ]?pin",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

        private readonly HashSet<string> secrets = new HashSet<string>(StringComparer.Ordinal);
        private readonly Regex pattern;

        /// <param name="token">The token of the request, or null.</param>
        /// <param name="body">The JSON body of the request, or null.</param>
        internal FogMask(string token, string body)
        {
            if (!string.IsNullOrEmpty(token)) { secrets.Add(token); }
            if (!string.IsNullOrEmpty(body)) { Collect(JsonNode.Parse(body), false); }
            // As the value is, in JSON text, and in an address. The longest first,
            // because one secret can hold another.
            var spelled = secrets
                .SelectMany(one =>
                {
                    var json = one.Replace("\\", "\\\\").Replace("\"", "\\\"");
                    return new[] { one, json, json.Replace("/", "\\/"), Uri.EscapeDataString(one) };
                })
                .Distinct().OrderByDescending(one => one.Length).Select(Regex.Escape).ToArray();
            pattern = spelled.Length == 0 ? null : new Regex(string.Join("|", spelled), RegexOptions.CultureInvariant);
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

        private string Text(string text) => pattern == null ? text : pattern.Replace(text, Hidden);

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
