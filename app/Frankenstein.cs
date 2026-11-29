// SPDX-License-Identifier: GPL-3.0-or-later
using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Windows.Forms;

internal static class Frankenstein
{
    [STAThread]
    private static int Main()
    {
        string directory = AppDomain.CurrentDomain.BaseDirectory;
        string script = Path.Combine(directory, "app", "Frankenstein.ps1");
        string logs = Path.Combine(directory, "app", "logs");
        try
        {
            if (!File.Exists(script))
                throw new FileNotFoundException("Mantenha a pasta app ao lado do launcher.", script);

            Directory.CreateDirectory(logs);
            string stamp = DateTime.Now.ToString("yyyyMMdd-HHmmss-fff");
            string outPath = Path.Combine(logs, "launcher-ui-" + stamp + ".out.log");
            string errPath = Path.Combine(logs, "launcher-ui-" + stamp + ".err.log");

            string powershell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            var start = new ProcessStartInfo
            {
                FileName = powershell,
                // Bypass: another user's machine may be on Restricted policy.
                Arguments = "-NoProfile -ExecutionPolicy Bypass -STA -File \"" + script + "\"",
                WorkingDirectory = directory,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8,
                StandardErrorEncoding = Encoding.UTF8
            };
            using (Process process = Process.Start(start))
            {
                if (process == null)
                    throw new InvalidOperationException("Não foi possível iniciar o PowerShell.");

                // Read both pipes while the script runs: a full pipe would
                // deadlock WaitForExit on a long error/log.
                var stdout = process.StandardOutput.ReadToEndAsync();
                var stderr = process.StandardError.ReadToEndAsync();
                process.WaitForExit();

                string output = stdout.Result;
                string errors = stderr.Result;
                try { File.WriteAllText(outPath, output, new UTF8Encoding(false)); } catch { }
                try { File.WriteAllText(errPath, errors, new UTF8Encoding(false)); } catch { }

                if (process.ExitCode != 0)
                {
                    string detail = (errors + "\n" + output).Trim();
                    if (detail.Length > 1600)
                        detail = detail.Substring(detail.Length - 1600);
                    if (detail.Length == 0)
                        detail = "O script do launcher não devolveu detalhes.";
                    MessageBox.Show(
                        "O launcher terminou com código " + process.ExitCode + ".\n\n" + detail +
                        "\n\nLogs completos:\n" + logs,
                        "Frankenstein", MessageBoxButtons.OK, MessageBoxIcon.Error);
                }
                return process.ExitCode;
            }
        }
        catch (Exception error)
        {
            try
            {
                Directory.CreateDirectory(logs);
                File.AppendAllText(
                    Path.Combine(logs, "launcher-ui-crash.log"),
                    DateTime.Now.ToString("O") + "\n" + error + "\n\n",
                    new UTF8Encoding(false));
            }
            catch { }
            MessageBox.Show(error.Message + "\n\nLogs: " + logs, "Frankenstein", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }
}
