using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Security.Principal;
using System.Windows.Forms;

internal static class InstallerLauncher
{
    [STAThread]
    private static int Main(string[] args)
    {
        try
        {
            string script = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "GGSystemMonitor", "Install.ps1");
            if (!File.Exists(script))
                throw new FileNotFoundException("Extract the entire ZIP into one folder and open Setup.exe there. Missing file:\n" + script);

            using (var identity = WindowsIdentity.GetCurrent())
            {
                string sid = identity.User.Value;
                if (args.Length > 1 || (args.Length == 1 && args[0] != sid))
                    throw new InvalidOperationException("Setup must run under the same Windows account that opened it.");

                if (!new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator))
                {
                    if (args.Length != 0)
                        throw new InvalidOperationException("Windows did not grant administrator access to setup.");
                    var elevate = new ProcessStartInfo(Application.ExecutablePath, sid) {
                        UseShellExecute = true, Verb = "runas"
                    };
                    using (var elevated = Process.Start(elevate))
                    {
                        elevated.WaitForExit();
                        return elevated.ExitCode;
                    }
                }
                return RunWizard(script, sid);
            }
        }
        catch (Exception error)
        {
            var windowsError = error as Win32Exception;
            if (windowsError != null && windowsError.NativeErrorCode == 1223)
            {
                MessageBox.Show("Setup was cancelled at the Windows permission prompt.", "GGSystemMonitor Setup",
                    MessageBoxButtons.OK, MessageBoxIcon.Information);
                return 1223;
            }
            ShowError(error.Message);
            return 1;
        }
    }

    private static int RunWizard(string script, string sid)
    {
        string host = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        var start = new ProcessStartInfo(host,
            "-NoProfile -NonInteractive -STA -ExecutionPolicy Bypass -File \"" + script + "\" -ExpectedUserSid " + sid) {
            WorkingDirectory = Path.GetDirectoryName(script),
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardError = true
        };
        using (var wizard = Process.Start(start))
        {
            var diagnostics = wizard.StandardError.ReadToEndAsync();
            wizard.WaitForExit();
            int status = wizard.ExitCode;
            if (status != 0)
            {
                string message = "Setup exited with code " + status + ".";
                if (diagnostics.Wait(500) && !String.IsNullOrWhiteSpace(diagnostics.Result))
                    message += "\n\n" + diagnostics.Result.Trim();
                ShowError(message);
            }
            return status;
        }
    }

    private static void ShowError(string message)
    {
        MessageBox.Show(message + "\n\nFor console diagnostics, open Install.bat in the extracted folder.\nSetup log: " +
            Path.Combine(Path.GetTempPath(), "GGSystemMonitor-install.log"), "GGSystemMonitor Setup",
            MessageBoxButtons.OK, MessageBoxIcon.Error);
    }
}
