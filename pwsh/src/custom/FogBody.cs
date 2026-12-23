// A value that a script gives for a request body goes out, or it is an error
// before the request.
//
// The generated converters drop a value that they cannot use, such as the text
// "x" for a field that holds a number, and the request then goes out without it.
// Set-FogApiStrictBody in the builders makes them call these methods.
// These messages do not have the value, because it can be a password. PowerShell
// puts a text that it could not convert before them, so JSON text can be there.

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
                    if (table[key] == null)
                    {
                        throw new FogBodyException($"The field '{key}' is null, and this module cannot send a null.");
                    }
                    yield return new KeyValuePair<string, object>(key.ToString(), table[key]);
                }
                yield break;
            }
            // An object that came from an answer has a member for each empty field,
            // and one for the fields that the document does not have.
            foreach (var one in PSObject.AsPSObject(source).Properties)
            {
                if (one.Name == "AdditionalProperties" && one.Value is IDictionary<string, object> others)
                {
                    foreach (var other in others) { yield return other; }
                }
                else if (one.Value != null)
                {
                    yield return new KeyValuePair<string, object>(one.Name, one.Value);
                }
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
                result = plain is string text && typeof(T) == typeof(DateTime?)
                    ? DateTime.Parse(text, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind)
                    : (object)converter(value);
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
