// A value whose type the v1 document does not state, such as `hostcount`.
//
// The generator gives such a value its own class Any, which holds nothing. So
// Set-FogApiUntypedValue in the builders makes it an `object` in the generated
// code, and these methods read and write it. The script gets what the server
// sent: a number, a text, a boolean, an array, or an object with members.

using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Management.Automation;
using FogSdk.Runtime;
using FogSdk.Runtime.Json;

namespace FogSdk
{
    internal static class FogValue
    {
        internal static object Read(JsonNode node)
        {
            // As an object, because a JsonNode turns into a string in a switch.
            switch ((object)node)
            {
                case null: return null;
                case JsonObject members: return ReadObject(members);
                case JsonArray items: return items.Select(Read).ToArray();
                case JsonBoolean yes: return yes.ToBoolean();
                case JsonNumber number: return ReadNumber(number.Value);
                default: return node.IsNull ? null : node.ToString();
            }
        }

        private static object ReadObject(JsonObject members)
        {
            // PowerShell takes no empty member name, and no two that differ only
            // in case. A dictionary holds both.
            if (members.Keys.Any(string.IsNullOrEmpty)
                || members.Keys.Distinct(StringComparer.OrdinalIgnoreCase).Count() != members.Keys.Count)
            {
                return members.Keys.ToDictionary(name => name, name => Read(members[name]));
            }
            var result = new PSObject();
            foreach (var name in members.Keys)
            {
                result.Properties.Add(new PSNoteProperty(name, Read(members[name])));
            }
            return result;
        }

        private static object ReadNumber(string text)
        {
            var culture = CultureInfo.InvariantCulture;
            if (int.TryParse(text, NumberStyles.AllowLeadingSign, culture, out var small)) { return small; }
            if (long.TryParse(text, NumberStyles.AllowLeadingSign, culture, out var large)) { return large; }
            return double.Parse(text, NumberStyles.Float, culture);
        }

        /// <summary>The converter of a value that comes from PowerShell: it stays as it is.</summary>
        internal static object Keep(object value) => value;

        /// <summary>
        /// The generated code calls ToJson on each value, and an `object` has none.
        /// </summary>
        internal static JsonNode ToJson(this object value, JsonObject container, SerializationMode mode)
        {
            if (value is PSObject wrapped && !(wrapped.BaseObject is PSCustomObject))
            {
                value = wrapped.BaseObject;
            }
            switch (value)
            {
                case null: return null;
                case IJsonSerializable model: return model.ToJson(container, mode);
                case string text: return new JsonString(text);
                case char letter: return new JsonString(letter.ToString());
                case bool yes: return new JsonBoolean(yes);
                case SwitchParameter on: return new JsonBoolean(on.IsPresent);
                case PSObject custom:
                    return WriteObject(custom.Properties.Select(one => new KeyValuePair<string, object>(one.Name, one.Value)), mode);
                case IDictionary pairs:
                    return WriteObject(pairs.Keys.Cast<object>().Select(key => new KeyValuePair<string, object>(key.ToString(), pairs[key])), mode);
                case IEnumerable items:
                    var list = new XNodeArray();
                    foreach (var item in items) { list.Add(item.ToJson(null, mode) ?? XNull.Instance); }
                    return list;
                case DateTime time: return new JsonString(FogBody.WithZone(time).ToString("o", CultureInfo.InvariantCulture));
                case double number: return new JsonNumber(number.ToString("R", CultureInfo.InvariantCulture));
                case IFormattable other when value.GetType().IsPrimitive || value is decimal:
                    return new JsonNumber(other.ToString(null, CultureInfo.InvariantCulture));
                default: return new JsonString(value.ToString());
            }
        }

        private static JsonObject WriteObject(IEnumerable<KeyValuePair<string, object>> members, SerializationMode mode)
        {
            var result = new JsonObject();
            foreach (var member in members)
            {
                result.Add(member.Key, member.Value.ToJson(null, mode) ?? XNull.Instance);
            }
            return result;
        }
    }
}
