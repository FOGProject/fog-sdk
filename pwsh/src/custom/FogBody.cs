// A value that a script gives for a request body goes out, or it is an error
// before the request.
//
// The generated converters drop a value that they cannot use, such as the text
// "x" for a field that holds a number, and the request then goes out without it.
// Set-FogApiStrictBody in the builders makes them call these methods.
// These messages do not have the value, because it can be a password.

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
    /// <summary>A value of a request body that cannot be sent.</summary>
    public class FogBodyException : ArgumentException
    {
        internal FogBodyException(string message) : base(message) { }
    }

    /// <summary>
    /// Converts the value of a parameter that takes a request body. PowerShell does it
    /// too, but its error repeats the value, which can hold a password. This error has
    /// only the message of FogBody, and no inner error. Add-FogApiBodyTransform in the
    /// builders puts it on the parameters of the exported commands. For a body from the
    /// pipeline, PowerShell keeps the piped object as the target of the error.
    /// </summary>
    [AttributeUsage(AttributeTargets.Property | AttributeTargets.Field)]
    public sealed class FogBodyTransformAttribute : ArgumentTransformationAttribute
    {
        private readonly Type model;

        public FogBodyTransformAttribute(Type model)
        {
            this.model = model;
        }

        public override object Transform(EngineIntrinsics engineIntrinsics, object inputData)
        {
            string message = null;
            try
            {
                return LanguagePrimitives.ConvertTo(inputData, model, CultureInfo.InvariantCulture);
            }
            catch (Exception problem)
            {
                for (var one = problem; one != null; one = one.InnerException)
                {
                    message = (one as FogBodyException)?.Message ?? message;
                }
            }
            throw new ArgumentTransformationMetadataException(
                message ?? "The value is not a JSON object, a table or an object that this command takes.");
        }
    }

    internal static class FogBody
    {
        /// <summary>
        /// Gives a body the names that the generated code looks for. The source is
        /// JSON text, a table, or an object with members. The script can use the
        /// name of the parameter or the one in the API, in any case.
        /// </summary>
        internal static IDictionary Named(Type model, object source)
        {
            if (source is PSObject wrapped && !(wrapped.BaseObject is PSCustomObject))
            {
                source = wrapped.BaseObject;
            }
            if (source is string text)
            {
                source = Parse(text);
            }
            var fields = Fields(model);
            var result = new Dictionary<string, object>();
            foreach (var one in Members(source))
            {
                var field = fields.FirstOrDefault(each =>
                    string.Equals(each.Key, one.Key, StringComparison.OrdinalIgnoreCase)
                    || string.Equals(each.Value.SerializedName, one.Key, StringComparison.OrdinalIgnoreCase));
                var name = field.Key ?? Group(model, one.Key);
                if (name == null && !TakesOthers(model))
                {
                    throw new FogBodyException($"The API has no field '{one.Key}' for this body.");
                }
                // An object that came from an answer has them all, so there they are
                // only left out. A field with one possible value is ReadOnly too, and
                // Create is then true.
                if (field.Value?.ReadOnly == true && !field.Value.Create && source is IDictionary)
                {
                    throw new FogBodyException($"The field '{one.Key}' is set by the server and cannot be sent.");
                }
                // FOG answers the number 2 in these two, and the document says boolean.
                // The body cannot hold it, so an object that came from an answer goes
                // out without it, and FOG keeps its value.
                if (!(source is IDictionary) && one.Value is int number && number == 2
                    && (name == "Diskselect" || name == "Newest"))
                {
                    continue;
                }
                // The generated code cannot send a null for a field of the document.
                if (one.Value == null && (name != null || !typeof(IAssociativeArray<object>).IsAssignableFrom(model)))
                {
                    throw new FogBodyException($"The field '{one.Key}' is null, and this module cannot send a null.");
                }
                name = name ?? one.Key;
                if (result.ContainsKey(name))
                {
                    throw new FogBodyException($"The body has '{name}' two times.");
                }
                result.Add(name, one.Value);
            }
            return result;
        }

        private static IEnumerable<KeyValuePair<string, object>> Members(object source)
        {
            if (source is IDictionary table)
            {
                foreach (var key in table.Keys)
                {
                    yield return new KeyValuePair<string, object>(key.ToString(), table[key]);
                }
                yield break;
            }
            // An object that came from an answer has a member for each empty field,
            // and one for the fields that the document does not have. Each of those
            // fields can be a member too, and the script can have changed it there.
            var members = PSObject.AsPSObject(source).Properties;
            var others = members["AdditionalProperties"]?.Value as IDictionary<string, object>;
            foreach (var one in members)
            {
                if (others != null && one.Name == "AdditionalProperties") { continue; }
                if (one.Value != null || others?.ContainsKey(one.Name) == true)
                {
                    yield return new KeyValuePair<string, object>(one.Name, one.Value);
                }
            }
            if (others == null) { yield break; }
            foreach (var other in others)
            {
                if (members[other.Key]?.Name != other.Key) { yield return other; }
            }
        }

        private static IDictionary Parse(string text)
        {
            JsonObject body = null;
            try
            {
                body = JsonNode.Parse(text) as JsonObject;
            }
            catch (Exception)
            {
                // The message below says it, without the text.
            }
            if (body == null)
            {
                throw new FogBodyException("The body is not a JSON object.");
            }
            return body.Keys.ToDictionary(name => name, name => FogValue.Read(body[name]));
        }

        /// <summary>Converts one value for a field, or for an item of a list.</summary>
        internal static object Convert<T>(string name, object value, Func<object, T> converter)
        {
            var field = name == null ? "An item of a list" : $"The field '{name}'";
            var plain = (value as PSObject)?.BaseObject ?? value;
            if (plain == null)
            {
                throw new FogBodyException($"{field} has no value.");
            }
            object result;
            try
            {
                // The generated code reads a date in the XML format only, and FOG
                // writes a date with a space.
                result = plain is DateTimeOffset moment && typeof(T) == typeof(DateTime?) ? moment.LocalDateTime
                    : !(plain is string text && typeof(T) == typeof(DateTime?)) ? converter(value)
                    : text.Length == 0 ? NoDate
                    : (object)DateTime.Parse(text, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind);
            }
            catch (Exception problem) when (!(problem is FogBodyException))
            {
                throw new FogBodyException($"{field} does not take this value ({problem.GetType().Name}).");
            }
            if (result == null || IsChanged(plain, result))
            {
                throw new FogBodyException($"{field} does not take this value of the type {plain.GetType().Name}.");
            }
            return result;
        }

        // Stands for the empty text, because the type of a date field cannot hold one.
        // FOG has no fraction of a second, so no answer has this date.
        private static readonly DateTime NoDate = new DateTime(1);

        /// <summary>
        /// A date as the text of the body. FOG clears a date on the empty text. It
        /// refuses that for a date with a time, and takes no other value to clear one.
        /// </summary>
        internal static string Date(string name, DateTime? value, string format)
        {
            if (value != NoDate)
            {
                return value == null ? null : WithZone(value.Value).ToString(format, CultureInfo.InvariantCulture);
            }
            if (format.Contains("HH"))
            {
                throw new FogBodyException($"The FOG API v1 cannot clear the date and time in '{name}'.");
            }
            return "";
        }

        /// <summary>
        /// FOG refuses a date and time with no zone. In PowerShell that is a local time,
        /// so the text gets the offset that the computer has on that date.
        /// </summary>
        internal static DateTime WithZone(DateTime value) =>
            value.Kind == DateTimeKind.Unspecified ? DateTime.SpecifyKind(value, DateTimeKind.Local) : value;

        // The converters of .NET round 1.5 to 2 for a whole number, make every number
        // but 0 a true, and give the text "True" for a boolean and the name of its
        // type for a list or a table.
        private static bool IsChanged(object plain, object result)
        {
            if (result is string)
            {
                return plain is bool || plain is PSCustomObject || (plain is IEnumerable && !(plain is string));
            }
            var isFraction = plain is double || plain is float || plain is decimal;
            if ((result is int && isFraction) || (result is bool && plain is IConvertible && !(plain is string)))
            {
                return System.Convert.ToDouble(plain, CultureInfo.InvariantCulture)
                    != System.Convert.ToDouble(result, CultureInfo.InvariantCulture);
            }
            return false;
        }

        // The name of each property and what the document says about it.
        private static Dictionary<string, InfoAttribute> Fields(Type model) =>
            model.GetInterfaces().Concat(new[] { model })
                .SelectMany(each => each.GetProperties())
                .Select(each => new
                {
                    each.Name,
                    Info = each.GetCustomAttributes(typeof(InfoAttribute), true).Cast<InfoAttribute>().FirstOrDefault(),
                })
                .Where(each => each.Info != null)
                .GroupBy(each => each.Name)
                .ToDictionary(each => each.Key, each => each.First().Info);

        // The generator gives the fields of an inner object their own parameters, such
        // as -ShareUsers for shares.users. The object itself is then on the internal
        // interface only, and there is nothing about it from the document.
        private static string Group(Type model, string name) =>
            model.GetInterfaces()
                .SelectMany(each => each.GetProperties())
                .FirstOrDefault(each => each.PropertyType.Namespace == "FogSdk.Models"
                    && string.Equals(each.Name, name.Replace("_", ""), StringComparison.OrdinalIgnoreCase))?.Name;

        private static bool TakesOthers(Type model) =>
            model.GetInterfaces().Any(each => each.IsGenericType && each.GetGenericTypeDefinition() == typeof(IAssociativeArray<>));
    }
}
