// Lanceur « PC Inspecteur.exe »
// Embarque PCInspecteur.ps1, composants.json et icone.ico. Le script est exécuté dans ce
// processus avec le moteur PowerShell 5.1 de Windows (pas de powershell.exe lancé en caché) ;
// l'icône est extraite dans %LOCALAPPDATA%\PCInspecteur ; les données (prix, configurations) vont dans le dossier caché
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
[assembly: AssemblyCopyright("PC Inspecteur")]
[assembly: AssemblyVersion("1.2.1.0")]
[assembly: AssemblyFileVersion("1.2.1.0")]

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
            // Fichiers annexes (icône) dans %LOCALAPPDATA%\PCInspecteur. Le script, lui, n'est jamais écrit sur le disque :
            // il est exécuté directement par ce programme (moteur PowerShell de Windows chargé en interne).
            string local = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "PCInspecteur");
            Directory.CreateDirectory(local);
            Extract("icone.ico", Path.Combine(local, "icone.ico"), true);
            try { File.Delete(Path.Combine(local, "PCInspecteur.ps1")); } catch (Exception) { }   // ancienne version
            // Reste d'une mise à jour : l'ancien exe renommé (voir « Mise à jour » dans le script)
            try { File.Delete(Path.Combine(Path.GetDirectoryName(exePath), "PC Inspecteur.ancien.exe")); } catch (Exception) { }

            // Données (prix saisis, configurations) : à côté de l'exe (clé USB) si on peut y écrire,
            // sinon dans %LOCALAPPDATA%\PCInspecteur.
            string data = PortableDataDir(Path.GetDirectoryName(exePath), local) ?? local;
            Directory.CreateDirectory(data);
            Extract("composants.json", Path.Combine(data, "composants.json"), false);

            string code;
            using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream("PCInspecteur.ps1"))
            using (StreamReader r = new StreamReader(s, System.Text.Encoding.UTF8))
                code = r.ReadToEnd();

            RunScript(code, local, data, exePath, noElevate);
            return 0;
        }
        catch (Exception ex)
        {
            while (ex is TargetInvocationException && ex.InnerException != null) ex = ex.InnerException;
            MessageBoxW(IntPtr.Zero, "Impossible de démarrer " + AppName + " :\n\n" + ex.Message, AppName, 0x10);
            return 1;
        }
    }

    // Exécute le script dans ce processus, sur le thread STA principal (nécessaire pour la fenêtre WPF).
    // System.Management.Automation (PowerShell 5.1, intégré à Windows) est chargé par réflexion :
    // aucune référence n'est nécessaire à la compilation.
    static void RunScript(string code, string appDir, string dataDir, string exePath, bool noElevate)
    {
        Assembly sma = Assembly.Load("System.Management.Automation, Version=3.0.0.0, Culture=neutral, PublicKeyToken=31bf3856ad364e35");
        Type tIss = sma.GetType("System.Management.Automation.Runspaces.InitialSessionState", true);
        Type tRf = sma.GetType("System.Management.Automation.Runspaces.RunspaceFactory", true);
        Type tOpt = sma.GetType("System.Management.Automation.Runspaces.PSThreadOptions", true);
        Type tPs = sma.GetType("System.Management.Automation.PowerShell", true);

        Type tRs = sma.GetType("System.Management.Automation.Runspaces.Runspace", true);

        object iss = Method(tIss, "CreateDefault").Invoke(null, null);
        object rs = Method(tRf, "CreateRunspace", tIss).Invoke(null, new object[] { iss });
        Property(tRs, "ThreadOptions").SetValue(rs, Enum.Parse(tOpt, "UseCurrentThread"), null);
        Property(tRs, "ApartmentState").SetValue(rs, System.Threading.ApartmentState.STA, null);
        Method(tRs, "Open").Invoke(rs, null);
        try
        {
            object ps = Method(tPs, "Create").Invoke(null, null);
            Property(tPs, "Runspace").SetValue(ps, rs, null);
            MethodInfo addParam = Method(tPs, "AddParameter", typeof(string), typeof(object));
            Method(tPs, "AddScript", typeof(string)).Invoke(ps, new object[] { code });
            addParam.Invoke(ps, new object[] { "AppDir", appDir });
            addParam.Invoke(ps, new object[] { "DataDir", dataDir });
            addParam.Invoke(ps, new object[] { "ExePath", exePath });
            if (noElevate) addParam.Invoke(ps, new object[] { "NoElevate", true });
            Method(tPs, "Invoke").Invoke(ps, null);
        }
        finally
        {
            try { Method(tRs, "Close").Invoke(rs, null); } catch (Exception) { }
        }
    }

    // Méthode publique non générique dont les paramètres correspondent exactement (évite les « correspondances ambiguës »,
    // par exemple Invoke() et Invoke<T>()).
    static MethodInfo Method(Type t, string name, params Type[] parameters)
    {
        foreach (MethodInfo m in t.GetMethods(BindingFlags.Public | BindingFlags.Instance | BindingFlags.Static))
        {
            if (m.Name != name || m.IsGenericMethodDefinition) continue;
            ParameterInfo[] ps = m.GetParameters();
            if (ps.Length != parameters.Length) continue;
            bool ok = true;
            for (int i = 0; i < ps.Length; i++) if (ps[i].ParameterType != parameters[i]) { ok = false; break; }
            if (ok) return m;
        }
        throw new MissingMethodException(t.FullName, name);
    }

    // Propriété publique, en partant du type le plus dérivé (évite l'ambiguïté des propriétés redéclarées).
    static PropertyInfo Property(Type t, string name)
    {
        for (Type x = t; x != null; x = x.BaseType)
        {
            PropertyInfo p = x.GetProperty(name, BindingFlags.Public | BindingFlags.Instance | BindingFlags.DeclaredOnly);
            if (p != null) return p;
        }
        throw new MissingMemberException(t.FullName, name);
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
