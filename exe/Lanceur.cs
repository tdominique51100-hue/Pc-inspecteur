// Lanceur « PC Inspecteur.exe »
// Embarque PCInspecteur.ps1, composants.json et icone.ico, les extrait dans
// %LOCALAPPDATA%\PCInspecteur puis lance l'interface via PowerShell 5.1 (sans console).
// Compatible C# 5 / .NET Framework 4 (compilable avec le csc.exe intégré à Windows).
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Security.Principal;
using System.Runtime.InteropServices;

[assembly: AssemblyTitle("PC Inspecteur")]
[assembly: AssemblyDescription("Diagnostic matériel, compatibilité, journaux, pilotes et configurateur PC")]
[assembly: AssemblyProduct("PC Inspecteur")]
[assembly: AssemblyCopyright("")]
[assembly: AssemblyVersion("1.0.0.0")]
[assembly: AssemblyFileVersion("1.0.0.0")]

static class Program
{
    const string AppName = "PC Inspecteur";

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern int MessageBoxW(IntPtr hWnd, string text, string caption, uint type);

    [STAThread]
    static int Main(string[] args)
    {
        bool noElevate = Array.IndexOf(args, "--no-elevate") >= 0;
        bool isAdmin = new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator);
        string exePath = Assembly.GetExecutingAssembly().Location;

        // Demande les droits administrateur ; en cas de refus, mode limité.
        if (!isAdmin && !noElevate)
        {
            try
            {
                ProcessStartInfo elev = new ProcessStartInfo(exePath, "--elevated");
                elev.Verb = "runas";
                elev.UseShellExecute = true;
                Process.Start(elev);
                return 0;
            }
            catch (Win32Exception)
            {
                noElevate = true;
            }
        }

        try
        {
            string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "PCInspecteur");
            Directory.CreateDirectory(dir);
            string script = Path.Combine(dir, "PCInspecteur.ps1");
            Extract("PCInspecteur.ps1", script, true);
            Extract("icone.ico", Path.Combine(dir, "icone.ico"), true);
            // Les prix modifiés par l'utilisateur sont conservés d'une version à l'autre.
            Extract("composants.json", Path.Combine(dir, "composants.json"), false);

            // PowerShell 64 bits même si ce lanceur tournait en 32 bits.
            string winDir = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
            string sys = (Environment.Is64BitOperatingSystem && !Environment.Is64BitProcess) ? "Sysnative" : "System32";
            string ps = Path.Combine(winDir, sys + @"\WindowsPowerShell\v1.0\powershell.exe");
            if (!File.Exists(ps)) ps = "powershell.exe";

            string arguments = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File \"" + script + "\"";
            if (noElevate) arguments += " -NoElevate";

            ProcessStartInfo psi = new ProcessStartInfo(ps, arguments);
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WorkingDirectory = dir;
            Process.Start(psi);
            return 0;
        }
        catch (Exception ex)
        {
            MessageBoxW(IntPtr.Zero, "Impossible de démarrer " + AppName + " :\n\n" + ex.Message, AppName, 0x10);
            return 1;
        }
    }

    static void Extract(string resource, string target, bool overwrite)
    {
        if (!overwrite && File.Exists(target)) return;
        using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream(resource))
        {
            if (s == null) throw new FileNotFoundException("Ressource interne manquante : " + resource);
            using (FileStream f = new FileStream(target, FileMode.Create, FileAccess.Write))
            {
                s.CopyTo(f);
            }
        }
    }
}
