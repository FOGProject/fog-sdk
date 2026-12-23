// An object whose names the document does not state, such as the firmware files or
// the preferences of a user.
//
// The generated class hides the names behind an interface, so ConvertTo-Json and
// Format-List showed an empty object. Set-FogApiDictionary in the builders gives
// each of these classes this base. PowerShell then sees a dictionary.

using System;
using System.Collections;
using System.ComponentModel;

namespace FogSdk
{
    [EditorBrowsable(EditorBrowsableState.Never)]
    public abstract class FogDictionary : IDictionary
    {
        /// <summary>The names and the values of the generated class.</summary>
        protected abstract IDictionary Pairs { get; }

        public ICollection Keys => Pairs.Keys;
        public ICollection Values => Pairs.Values;
        public int Count => Pairs.Count;
        public IDictionaryEnumerator GetEnumerator() => Pairs.GetEnumerator();

        IEnumerator IEnumerable.GetEnumerator() => Pairs.GetEnumerator();
        object IDictionary.this[object key] { get => Pairs[key]; set => Pairs[key] = value; }
        void IDictionary.Add(object key, object value) => Pairs.Add(key, value);
        void IDictionary.Clear() => Pairs.Clear();
        bool IDictionary.Contains(object key) => Pairs.Contains(key);
        void IDictionary.Remove(object key) => Pairs.Remove(key);
        void ICollection.CopyTo(Array array, int index) => Pairs.CopyTo(array, index);
        bool IDictionary.IsFixedSize => false;
        bool IDictionary.IsReadOnly => false;
        bool ICollection.IsSynchronized => false;
        object ICollection.SyncRoot => Pairs.SyncRoot;
    }
}
