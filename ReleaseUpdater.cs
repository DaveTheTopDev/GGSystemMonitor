using System;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net.Http;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using Newtonsoft.Json.Linq;

namespace GGSystemMonitor
{
    internal sealed class ReleaseUpdate
    {
        private const string Repository = "DaveTheTopDev/GGSystemMonitor";
        private const long MaxAssetBytes = 512L * 1024 * 1024;
        // Leave room for the PowerShell executable path within Windows' 32,767-character limit.
        internal const int MaxWorkerArgumentLength = 32000;
        internal Version Version { get; }
        internal string Tag { get; }
        internal string DownloadUrl { get; }
        internal string Sha256 { get; }
        internal long Size { get; }

        private ReleaseUpdate(Version version, string tag, string url, string sha256, long size)
        {
            Version = version;
            Tag = tag;
            DownloadUrl = url;
            Sha256 = sha256;
            Size = size;
        }

        internal static async Task<ReleaseUpdate> CheckAsync(Version installed = null)
        {
            try
            {
                using (var client = new HttpClient { Timeout = TimeSpan.FromSeconds(12), MaxResponseContentBufferSize = 1024 * 1024 })
                {
                    client.DefaultRequestHeaders.UserAgent.ParseAdd("GGSystemMonitor/" + Program.VERSION);
                    client.DefaultRequestHeaders.Accept.ParseAdd("application/vnd.github+json");
                    string json = await client.GetStringAsync("https://api.github.com/repos/" + Repository + "/releases/latest")
                        .ConfigureAwait(false);
                    return Parse(json, installed ?? new Version(Program.VERSION), Environment.Is64BitProcess ? "win-x64" : "win-x86");
                }
            }
            catch (Exception error) when (error is HttpRequestException || error is TaskCanceledException ||
                error is Newtonsoft.Json.JsonException || error is ArgumentException ||
                error is FormatException || error is InvalidCastException || error is OverflowException)
            {
                return null; // No trusted update available; the app works offline.
            }
        }

        internal static ReleaseUpdate Parse(string json, Version installed, string runtime)
        {
            var release = JObject.Parse(json);
            string tag = (string)release["tag_name"] ?? "";
            if (!Regex.IsMatch(tag, @"\A[vV]?[0-9]+\.[0-9]+\.[0-9]+\z") ||
                !Version.TryParse(tag.TrimStart('v', 'V'), out var version) || version <= installed ||
                (bool?)release["prerelease"] != false || (bool?)release["draft"] != false ||
                !(release["assets"] is JArray assets) || (runtime != "win-x64" && runtime != "win-x86"))
                return null;

            var allowed = runtime == "win-x64"
                ? new[] { $"GGSystemMonitor-{version}-{runtime}.zip", $"GGSystemMonitorRelease-V{version}.zip", $"GGSystemMonitor-V{version}.zip" }
                : new[] { $"GGSystemMonitor-{version}-{runtime}.zip" };
            foreach (string name in allowed)
            foreach (var token in assets)
            {
                if (!(token is JObject asset) || (string)asset["name"] != name || (string)asset["state"] != "uploaded") continue;
                string url = (string)asset["browser_download_url"], digest = (string)asset["digest"] ?? "";
                long? size = (long?)asset["size"];
                if (url == $"https://github.com/{Repository}/releases/download/{tag}/{name}" &&
                    Regex.IsMatch(digest, @"\Asha256:[0-9a-fA-F]{64}\z") && size > 0 && size <= MaxAssetBytes)
                    return new ReleaseUpdate(version, tag, url, digest.Substring(7), size.Value);
            }
            return null;
        }

        internal bool CanInstall(string target) => File.Exists(Path.Combine(target, "Uninstall.bat"));

        internal string BuildWorkerArguments(string target, int parentPid, string userSid)
        {
            string worker;
            using (var stream = typeof(ReleaseUpdate).Assembly.GetManifestResourceStream("GGSystemMonitor.UpdateWorker.ps1"))
            using (var compressed = new MemoryStream())
            {
                using (var gzip = new GZipStream(compressed, CompressionMode.Compress, true)) stream.CopyTo(gzip);
                worker = Convert.ToBase64String(compressed.ToArray());
            }
            string command =
                "$ErrorActionPreference='Stop';" +
                "$m=[IO.MemoryStream]::new([Convert]::FromBase64String('" + worker + "'));" +
                "$g=[IO.Compression.GZipStream]::new($m,[IO.Compression.CompressionMode]::Decompress);" +
                "$r=[IO.StreamReader]::new($g);" +
                "try{$script=$r.ReadToEnd()}finally{$r.Dispose()};" +
                $"& ([scriptblock]::Create($script)) -TargetDir {Quote(target)} -ParentPid {parentPid}" +
                $" -ExpectedUserSid {Quote(userSid)} -Version {Quote(Version.ToString())} -Tag {Quote(Tag)} -AssetUrl {Quote(DownloadUrl)}" +
                $" -Sha256 {Quote(Sha256)} -Size {Size}";
            string arguments = "-NoProfile -NonInteractive -STA -WindowStyle Hidden -EncodedCommand " +
                Convert.ToBase64String(Encoding.Unicode.GetBytes(command));
            if (arguments.Length > MaxWorkerArgumentLength) throw new InvalidOperationException("The updater command is too long.");
            return arguments;
        }

        private static string Quote(string value) => "'" + value.Replace("'", "''") + "'";

        internal void Start(string target)
        {
            using (var identity = WindowsIdentity.GetCurrent())
            using (var current = Process.GetCurrentProcess())
            using (var updater = Process.Start(new ProcessStartInfo
            {
                FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),
                    @"WindowsPowerShell\v1.0\powershell.exe"),
                WorkingDirectory = Environment.GetFolderPath(Environment.SpecialFolder.System),
                Arguments = BuildWorkerArguments(target, current.Id, identity.User.Value),
                UseShellExecute = true, Verb = "runas", WindowStyle = ProcessWindowStyle.Hidden
            }))
            {
                if (updater == null) throw new InvalidOperationException("Windows did not start the updater.");
            }
        }
    }
}
