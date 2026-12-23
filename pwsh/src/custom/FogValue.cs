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
using System.Numerics;
using System.Reflection;
using FogSdk.Models;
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
            var values = members.Keys.ToDictionary(name => name, name => Read(members[name]));
            // PowerShell takes no empty member name, no two that differ only in case,
            // and none that it keeps for itself, such as psobject. A dictionary holds
            // them all.
            if (values.Keys.Distinct(StringComparer.OrdinalIgnoreCase).Count() != values.Count) { return values; }
            try
            {
                var result = new PSObject();
                foreach (var one in values)
                {
                    result.Properties.Add(new PSNoteProperty(one.Key, one.Value));
                }
                return result;
            }
            catch (Exception)
            {
                return values;
            }
        }

        internal static object ReadNumber(string text)
        {
            var culture = CultureInfo.InvariantCulture;
            if (int.TryParse(text, NumberStyles.AllowLeadingSign, culture, out var small)) { return small; }
            if (long.TryParse(text, NumberStyles.AllowLeadingSign, culture, out var large)) { return large; }
            return double.Parse(text, NumberStyles.Float, culture);
        }

        /// <summary>
        /// Reads a field that the document does not name. The generated runtime calls
        /// this; Set-FogApiOtherField in the builders puts the call there.
        /// </summary>
        internal static T ReadOther<T>(JsonNode node)
        {
            // The matches of a search. The generated code has no reader of a list here.
            if (typeof(T) == typeof(List<INamedId>) && (object)node is JsonArray items)
            {
                return (T)(object)items.Select(NamedId.FromJson).ToList();
            }
            return (T)node.ToValue();
        }

        /// <summary>
        /// Shows the fields that the document does not name as members of the object,
        /// so $found.host works, and Format-List and ConvertTo-Json have them.
        /// </summary>
        internal static void Show<T>(IAssociativeArray<T> model)
        {
            var others = model.AdditionalProperties;
            if (others.Count == 0) { return; }
            var members = PSObject.AsPSObject(model).Properties;
            foreach (var name in others.Keys)
            {
                // A name that the class has already stays what it is. The field is
                // then only in AdditionalProperties.
                if (string.IsNullOrEmpty(name) || members[name] != null
                    || model.GetType().GetMember(name, BindingFlags.Public | BindingFlags.Instance | BindingFlags.IgnoreCase).Length > 0)
                {
                    continue;
                }
                try { members.Add(new OtherField<T>(name, others)); }
                catch (Exception)
                {
                    // PowerShell keeps some names for itself, such as psobject. That
                    // must not lose the answer, so this field is no member either.
                }
            }
        }

        // It reads and writes the field of the object, so a change of it is sent.
        private sealed class OtherField<T> : PSNoteProperty
        {
            private readonly IDictionary<string, T> _others;

            internal OtherField(string name, IDictionary<string, T> others) : base(name, null) => _others = others;

            public override object Value
            {
                get => _others.TryGetValue(Name, out var value) ? value : default;
                set => _others[Name] = (T)LanguagePrimitives.ConvertTo(value, typeof(T), CultureInfo.InvariantCulture);
            }

            // PowerShell adds a copy to the object.
            public override PSMemberInfo Copy() => new OtherField<T>(Name, _others);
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
                case IFormattable number when value.GetType().IsPrimitive || value is decimal || value is BigInteger:
                    return new JsonNumber(number.ToString(null, CultureInfo.InvariantCulture));
                case IFormattable other:
                    // The ISO form. netstandard2.0 does not have the last two types.
                    var iso = value is DateTimeOffset || value.GetType().FullName == "System.DateOnly" || value.GetType().FullName == "System.TimeOnly";
                    return new JsonString(other.ToString(iso ? "o" : null, CultureInfo.InvariantCulture));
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
