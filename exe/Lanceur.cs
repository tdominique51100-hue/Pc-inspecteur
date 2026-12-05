// Lanceur « PC Inspecteur.exe »
// Embarque PCInspecteur.ps1, composants.json et icone.ico. Le programme est extrait dans
// %LOCALAPPDATA%\PCInspecteur ; les données (prix, configurations) vont dans le dossier caché
// « PC Inspecteur - données » à côté de l'exe (usage portable sur clé USB), ou dans
// %LOCALAPPDATA%\PCInspecteur si cet emplacement est en lecture seule.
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
            // Programme : extrait dans %LOCALAPPDATA%\PCInspecteur (rien à copier à côté de l'exe).
            string local = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "PCInspecteur");
            string dir = local;
            Directory.CreateDirectory(dir);
            string script = Path.Combine(dir, "PCInspecteur.ps1");
            Extract("PCInspecteur.ps1", script, true);
            Extract("icone.ico", Path.Combine(dir, "icone.ico"), true);

            // Données (prix saisis, configurations) : à côté de l'exe (clé USB) si on peut y écrire,
            // sinon dans %LOCALAPPDATA%\PCInspecteur.
            string data = PortableDataDir(Path.GetDirectoryName(exePath), local) ?? local;
            Directory.CreateDirectory(data);
            Extract("composants.json", Path.Combine(data, "composants.json"), false);

            // PowerShell 64 bits même si ce lanceur tournait en 32 bits.
            string winDir = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
            string sys = (Environment.Is64BitOperatingSystem && !Environment.Is64BitProcess) ? "Sysnative" : "System32";
            string ps = Path.Combine(winDir, sys + @"\WindowsPowerShell\v1.0\powershell.exe");
            if (!File.Exists(ps)) ps = "powershell.exe";

            string arguments = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File \"" + script + "\"";
            if (noElevate) arguments += " -NoElevate";
            arguments += " -DataDir \"" + data.TrimEnd('\\') + "\"";

            ProcessStartInfo psi = new ProcessStartInfo(ps, arguments);
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WorkingDirectory = dir;
            string log = Path.Combine(local, "erreur-demarrage.log");
            try { File.Delete(log); } catch (Exception) { }
            Process p = Process.Start(psi);
            // Si PowerShell s'arrête tout de suite en erreur, on le dit au lieu de ne rien afficher.
            if (p != null && p.WaitForExit(20000) && p.ExitCode != 0 && p.ExitCode != 2)   // 2 : le script a déjà affiché l'erreur
            {
                MessageBoxW(IntPtr.Zero, "PC Inspecteur s'est arrêté au démarrage (code " + p.ExitCode + ").\n\n" +
                    "Causes possibles : antivirus qui bloque PowerShell, ou PowerShell désactivé sur ce PC.\n\n" +
                    "Essai manuel : clic droit sur " + script + " puis « Exécuter avec PowerShell ».", AppName, 0x10);
                return 1;
            }
            return 0;
        }
        catch (Exception ex)
        {
            MessageBoxW(IntPtr.Zero, "Impossible de démarrer " + AppName + " :\n\n" + ex.Message, AppName, 0x10);
            return 1;
        }
    }

    // Dossier caché « PC Inspecteur - données » à côté de l'exe ; null si l'emplacement est en lecture seule.
    static string PortableDataDir(string exeDir, string local)
    {
        try
        {
            string d = Path.Combine(exeDir, "PC Inspecteur - données");
            bool isNew = !Directory.Exists(d);
            DirectoryInfo di = Directory.CreateDirectory(d);
            string test = Path.Combine(d, ".test");
            File.WriteAllText(test, "ok");
            File.Delete(test);
            if (isNew)
            {
                di.Attributes |= FileAttributes.Hidden;
                // Reprend les prix et configurations d'une version précédente installée sur ce PC.
                foreach (string f in new string[] { "composants.json", "mes-configs.json" })
                {
                    string src = Path.Combine(local, f);
                    if (File.Exists(src) && !File.Exists(Path.Combine(d, f))) File.Copy(src, Path.Combine(d, f));
                }
            }
            return d;
        }
        catch (Exception) { return null; }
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
