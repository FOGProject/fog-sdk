// The two routes that answer with text. The generator reads JSON only, and writes
// null for the text, so both commands ended with a null reference. overrideOnOk is
// the place that it leaves for such a change.

using System.Management.Automation;
using System.Net.Http;
using System.Threading.Tasks;

namespace FogSdk.Cmdlets
{
    internal static class FogTextAnswer
    {
        internal static async Task<bool> Write(PSCmdlet command, HttpResponseMessage answer)
        {
            command.WriteObject(await answer.Content.ReadAsStringAsync());
            return true;
        }
    }

    public partial class ExportFgSystem_Export
    {
        partial void overrideOnOk(HttpResponseMessage responseMessage, Task<string> response, ref Task<bool> returnNow) =>
            returnNow = FogTextAnswer.Write(this, responseMessage);
    }

    public partial class GetFgSystemMetric_Get
    {
        partial void overrideOnOk(HttpResponseMessage responseMessage, Task<string> response, ref Task<bool> returnNow) =>
            returnNow = FogTextAnswer.Write(this, responseMessage);
    }
}
