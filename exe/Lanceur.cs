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
[assembly: AssemblyVersion("1.6.0.0")]
[assembly: AssemblyFileVersion("1.6.0.0")]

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
            // Catalogue d'origine de cette version : le script s'en sert pour mettre à jour la copie de l'utilisateur (prix conservés).
            try { Extract("composants.json", Path.Combine(local, "composants-origine.json"), true); } catch (Exception) { }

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

// Démarrage sur le BIOS / UEFI : positionne le bit EFI_OS_INDICATIONS_BOOT_TO_FW_UI de la variable
// UEFI standard OsIndications (même mécanisme que « shutdown /fw »). La consigne est gardée dans la
// mémoire de la carte mère : elle s'applique au prochain démarrage, après un redémarrage ou un arrêt.
// Utilisé depuis le script : [PCInspecteurFirmware]::GetState() / SetBootToFirmware($true|$false)
public static class PCInspecteurFirmware
{
    const string EfiGlobal = "{8BE4DF61-93CA-11D2-AA0D-00E098032B8C}";
    const ulong BootToFwUi = 1;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern uint GetFirmwareEnvironmentVariableExW(string name, string guid, byte[] buffer, uint size, out uint attributes);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool SetFirmwareEnvironmentVariableExW(string name, string guid, byte[] value, uint size, uint attributes);
    [DllImport("kernel32.dll")]
    static extern IntPtr GetCurrentProcess();
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool LookupPrivilegeValueW(string system, string name, out long luid);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll, ref TokPriv newState, int len, IntPtr prev, IntPtr retLen);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr h);

    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    struct TokPriv { public int Count; public long Luid; public int Attr; }

    static void EnablePrivilege()
    {
        IntPtr tok;
        if (!OpenProcessToken(GetCurrentProcess(), 0x28, out tok)) throw new Win32Exception(Marshal.GetLastWin32Error());
        try
        {
            TokPriv tp = new TokPriv(); tp.Count = 1; tp.Attr = 2;
            if (!LookupPrivilegeValueW(null, "SeSystemEnvironmentPrivilege", out tp.Luid)) throw new Win32Exception(Marshal.GetLastWin32Error());
            if (!AdjustTokenPrivileges(tok, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero)) throw new Win32Exception(Marshal.GetLastWin32Error());
            int err = Marshal.GetLastWin32Error();
            if (err == 1300) throw new Win32Exception(err); // privilège non accordé (pas administrateur)
        }
        finally { CloseHandle(tok); }
    }

    static bool Read(string name, out ulong value, out uint attr)
    {
        byte[] buf = new byte[8]; value = 0;
        uint n = GetFirmwareEnvironmentVariableExW(name, EfiGlobal, buf, (uint)buf.Length, out attr);
        if (n == 0) return false;
        value = BitConverter.ToUInt64(buf, 0);
        return true;
    }

    // -1 = non pris en charge (BIOS ancien ou firmware sans cette option), 0 = pas programmé, 1 = programmé
    public static int GetState()
    {
        EnablePrivilege();
        ulong sup, cur; uint attr;
        if (!Read("OsIndicationsSupported", out sup, out attr) || (sup & BootToFwUi) == 0) return -1;
        if (!Read("OsIndications", out cur, out attr)) return 0;
        return (cur & BootToFwUi) != 0 ? 1 : 0;
    }

    public static void SetBootToFirmware(bool on)
    {
        EnablePrivilege();
        ulong sup, cur; uint attr;
        if (!Read("OsIndicationsSupported", out sup, out attr) || (sup & BootToFwUi) == 0)
            throw new InvalidOperationException("Ce PC ne permet pas d'ouvrir le BIOS depuis Windows.");
        if (!Read("OsIndications", out cur, out attr)) { cur = 0; attr = 7; } // NV + BS + RT
        cur = on ? (cur | BootToFwUi) : (cur & ~BootToFwUi);
        byte[] b = BitConverter.GetBytes(cur);
        if (!SetFirmwareEnvironmentVariableExW("OsIndications", EfiGlobal, b, (uint)b.Length, attr == 0 ? 7u : attr))
            throw new Win32Exception(Marshal.GetLastWin32Error());
    }
}
