<#
  Builds ThrottleTray Lite with the C# compiler that ships with Windows (.NET Framework 4).
  No SDK or extra tools needed.

    dist\ThrottleTrayLite-Setup.exe   the one file to share: the installer, with the app packed inside
    obj\ThrottleTrayLite.exe          the app itself (runs src\ThrottleTrayLite.ps1 inside itself)

  The version comes from the VERSION file (semantic versioning: MAJOR.MINOR.PATCH, e.g. 1.2.0
  or 1.3.0-beta.1) and is stamped into both exes and the Settings > Apps entry.

  Run:  powershell -ExecutionPolicy Bypass -File .\build.ps1
#>
$ErrorActionPreference = 'Stop'
$root     = Split-Path -Parent $MyInvocation.MyCommand.Path
$src      = Join-Path $root 'src'
$obj      = Join-Path $root 'obj'
$dist     = Join-Path $root 'dist'
$icon     = Join-Path $src 'ThrottleTrayLite.ico'
$manifest = Join-Path $obj 'app.manifest'
$appExe   = Join-Path $obj 'ThrottleTrayLite.exe'
$setupExe = Join-Path $dist 'ThrottleTrayLite-Setup.exe'

# ------------------------------------------------------------------ version

# The official semver.org pattern.
$semver = '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-((?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?(?:\+([0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*))?$'
$version = (Get-Content -LiteralPath (Join-Path $root 'VERSION') -Raw).Trim()
if ($version -notmatch $semver) { throw "VERSION must be a semantic version like 1.2.3 or 1.2.3-beta.1, not '$version'." }
# Windows file versions are four numbers, so 1.2.3-beta.1 becomes 1.2.3.0 there; the full
# semver is kept as the product version.
$fileVersion = '{0}.{1}.{2}.0' -f $Matches[1], $Matches[2], $Matches[3]
"Version $version"

New-Item -ItemType Directory -Force -Path $obj, $dist | Out-Null

# asInvoker: the exes ask for admin rights themselves. Without a manifest, Windows would guess
# from the word "Setup"/"Uninstall" in the name and force an admin prompt on its own.
Set-Content -LiteralPath $manifest -Encoding UTF8 -Value @"
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <assemblyIdentity version="$fileVersion" name="ThrottleTrayLite"/>
  <trustInfo xmlns="urn:schemas-microsoft-com:asm.v2">
    <security>
      <requestedPrivileges xmlns="urn:schemas-microsoft-com:asm.v3">
        <requestedExecutionLevel level="asInvoker" uiAccess="false"/>
      </requestedPrivileges>
    </security>
  </trustInfo>
  <compatibility xmlns="urn:schemas-microsoft-com:compatibility.v1">
    <application>
      <supportedOS Id="{8e0f7a12-bfb3-4fe8-b9a5-48fd50a15a9a}"/>
    </application>
  </compatibility>
</assembly>
"@

function Invoke-Compile([string[]]$Code, [string]$OutExe, [string[]]$Resources) {
    $cp = New-Object System.CodeDom.Compiler.CompilerParameters
    $cp.GenerateExecutable = $true
    $cp.GenerateInMemory = $false
    $cp.OutputAssembly = $OutExe
    $cp.CompilerOptions = "/target:winexe /optimize+ /platform:anycpu /win32icon:`"$icon`" /win32manifest:`"$manifest`""
    foreach ($ref in 'System.dll', 'System.Core.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll', [PSObject].Assembly.Location) {
        [void]$cp.ReferencedAssemblies.Add($ref)
    }
    foreach ($r in $Resources) { [void]$cp.EmbeddedResources.Add($r) }
    $result = (New-Object Microsoft.CSharp.CSharpCodeProvider).CompileAssemblyFromSource($cp, $Code)
    if ($result.Errors.HasErrors) {
        $result.Errors | ForEach-Object { "$($_.ErrorNumber) line $($_.Line): $($_.ErrorText)" }
        throw "Couldn't build $OutExe"
    }
    "Built $OutExe ($((Get-Item -LiteralPath $OutExe).Length) bytes)"
}

# ------------------------------------------------------------------ the app

$appCode = @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Security.Principal;
using System.Windows.Forms;

[assembly: AssemblyTitle("ThrottleTray Lite")]
[assembly: AssemblyProduct("ThrottleTray Lite")]
[assembly: AssemblyDescription("Per-app upload limits for Windows")]
[assembly: AssemblyVersion("@@FILEVERSION@@")]
[assembly: AssemblyFileVersion("@@FILEVERSION@@")]
[assembly: AssemblyInformationalVersion("@@VERSION@@")]

static class ThrottleTrayLiteApp
{
    [STAThread]
    static int Main(string[] args)
    {
        string dir = AppDomain.CurrentDomain.BaseDirectory;
        string script = Path.Combine(dir, "ThrottleTrayLite.ps1");
        string first = args.Length > 0 ? args[0].ToLowerInvariant() : "";
        bool startup = first == "/startup";
        bool snapshot = first == "/snapshot" && args.Length > 1;

        bool admin = new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator);
        if (!admin && !snapshot)
        {
            // Ask for admin rights by relaunching this exe; the prompt shows this app's name and icon.
            ProcessStartInfo self = new ProcessStartInfo(Process.GetCurrentProcess().MainModule.FileName, startup ? "/startup" : "");
            self.UseShellExecute = true;
            self.Verb = "runas";
            try { Process.Start(self); return 0; }
            catch (Win32Exception) { }   // prompt declined: open view-only
        }

        if (!File.Exists(script))
        {
            MessageBox.Show("ThrottleTrayLite.ps1 is missing from " + dir, "ThrottleTray Lite", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }

        try
        {
            InitialSessionState iss = InitialSessionState.CreateDefault();
            iss.ExecutionPolicy = Microsoft.PowerShell.ExecutionPolicy.Bypass;
            using (Runspace rs = RunspaceFactory.CreateRunspace(iss))
            {
                rs.ThreadOptions = PSThreadOptions.UseCurrentThread;
                rs.Open();
                using (PowerShell ps = PowerShell.Create())
                {
                    ps.Runspace = rs;
                    ps.AddCommand(script);
                    if (snapshot) ps.AddParameter("Snapshot", args[1]);
                    else
                    {
                        if (!admin) ps.AddParameter("ReadOnly");
                        if (startup) ps.AddParameter("Minimized");
                    }
                    ps.Invoke();
                    if (snapshot && ps.Streams.Error.Count > 0)
                        File.WriteAllText(args[1] + ".errors.txt", string.Join(Environment.NewLine, ps.Streams.Error));
                }
            }
            return 0;
        }
        catch (Exception ex)
        {
            if (snapshot) { File.WriteAllText(args[1] + ".errors.txt", ex.ToString()); return 1; }
            MessageBox.Show("ThrottleTray Lite couldn't start:\n" + ex.Message, "ThrottleTray Lite", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }
}
'@

# ------------------------------------------------------------------ the installer

$setupCode = @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Windows.Forms;

[assembly: AssemblyTitle("ThrottleTray Lite Setup")]
[assembly: AssemblyProduct("ThrottleTray Lite")]
[assembly: AssemblyDescription("Installs ThrottleTray Lite")]
[assembly: AssemblyVersion("@@FILEVERSION@@")]
[assembly: AssemblyFileVersion("@@FILEVERSION@@")]
[assembly: AssemblyInformationalVersion("@@VERSION@@")]

static class Setup
{
    public const string AppName = "ThrottleTray Lite";
    public const string Version = "@@VERSION@@";
    static readonly string[] Payload = { "ThrottleTrayLite.exe", "ThrottleTrayLite.ps1", "ThrottleTrayLite.ico", "NetMonitor.cs", "Install.ps1" };

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool MoveFileEx(string existingFileName, string newFileName, int flags);

    public static string InstallDir
    {
        get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), AppName); }
    }

    // Where the app downloads updates (only administrators can change it); /update leaves its log here.
    public static string UpdateDir
    {
        get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), AppName, "Update"); }
    }

    static bool IsAdmin()
    {
        return new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator);
    }

    static bool Has(string[] args, string flag)
    {
        foreach (string a in args) if (string.Equals(a, flag, StringComparison.OrdinalIgnoreCase)) return true;
        return false;
    }

    public static Icon LoadIcon(int size)
    {
        using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream("ThrottleTrayLite.ico"))
            return new Icon(s, size, size);
    }

    [STAThread]
    static int Main(string[] args)
    {
        Application.EnableVisualStyles();
        string self = Process.GetCurrentProcess().MainModule.FileName;
        bool silent = Has(args, "/silent");
        bool uninstall = Has(args, "/uninstall");
        bool fromTemp = Has(args, "/fromtemp");
        bool update = Has(args, "/update");

        int snap = Array.FindIndex(args, a => string.Equals(a, "/snapshot", StringComparison.OrdinalIgnoreCase));
        if (snap >= 0 && snap + 1 < args.Length) return Snapshot(args[snap + 1]);

        if (!IsAdmin())
        {
            ProcessStartInfo psi = new ProcessStartInfo(self, string.Join(" ", args));
            psi.UseShellExecute = true;
            psi.Verb = "runas";
            try
            {
                Process p = Process.Start(psi);
                p.WaitForExit();
                try { return p.ExitCode; } catch { return 0; }
            }
            catch (Win32Exception) { return 1223; }   // admin prompt declined
        }

        if (uninstall)
        {
            if (!fromTemp && self.StartsWith(InstallDir + "\\", StringComparison.OrdinalIgnoreCase))
            {
                // Windows can't delete the folder this exe runs from, so hand off to a temporary copy.
                string tmp = Path.Combine(Path.GetTempPath(), "ThrottleTrayLite-Uninstall-" + Guid.NewGuid().ToString("N").Substring(0, 8) + ".exe");
                File.Copy(self, tmp, true);
                ProcessStartInfo psi = new ProcessStartInfo(tmp, "/uninstall /fromtemp" + (silent ? " /silent" : ""));
                psi.UseShellExecute = false;
                Process.Start(psi);
                return 0;
            }
            if (!silent && MessageBox.Show("Remove ThrottleTray Lite and every limit it set?", AppName + " Uninstall",
                    MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes)
                return 1;
            string log;
            bool ok = RunInstaller(true, false, false, false, out log);
            if (fromTemp) MoveFileEx(self, null, 4);   // MOVEFILE_DELAY_UNTIL_REBOOT: clean up this temp copy
            if (!silent)
                MessageBox.Show(ok ? "ThrottleTray Lite was removed." : "Uninstall hit a problem:\n\n" + log, AppName + " Uninstall",
                    MessageBoxButtons.OK, ok ? MessageBoxIcon.Information : MessageBoxIcon.Warning);
            return ok ? 0 : 2;
        }

        if (update)
        {
            // The app updating itself (its Start-UpdateInstall). Keep this flag working in every
            // later version: older copies of the app run the new installer with it. No window; it
            // keeps the start-with-Windows choice, starts the app again in the tray, and leaves a log.
            string log;
            bool ok = RunInstaller(false, false, false, true, out log);
            try { if (Directory.Exists(UpdateDir)) File.WriteAllText(Path.Combine(UpdateDir, "setup.log"), log); } catch { }
            return ok ? 0 : 2;
        }

        if (silent)
        {
            string log;
            return RunInstaller(false, !Has(args, "/nostartup"), Has(args, "/launch"), false, out log) ? 0 : 2;
        }

        Application.Run(new SetupForm());
        return 0;
    }

    // Unpacks the app and Install.ps1 to a temp folder and runs Install.ps1 inside this process.
    public static bool RunInstaller(bool uninstall, bool startWithWindows, bool launch, bool update, out string log)
    {
        string work = Path.Combine(Path.GetTempPath(), "ThrottleTrayLite-Setup-" + Guid.NewGuid().ToString("N").Substring(0, 8));
        StringBuilder lines = new StringBuilder();
        bool ok = true;
        try
        {
            Directory.CreateDirectory(work);
            Assembly asm = Assembly.GetExecutingAssembly();
            foreach (string name in Payload)
            {
                using (Stream s = asm.GetManifestResourceStream(name))
                using (FileStream f = File.Create(Path.Combine(work, name)))
                    s.CopyTo(f);
            }
            InitialSessionState iss = InitialSessionState.CreateDefault();
            iss.ExecutionPolicy = Microsoft.PowerShell.ExecutionPolicy.Bypass;
            using (Runspace rs = RunspaceFactory.CreateRunspace(iss))
            {
                rs.Open();
                using (PowerShell ps = PowerShell.Create())
                {
                    ps.Runspace = rs;
                    ps.AddCommand(Path.Combine(work, "Install.ps1"));
                    ps.AddParameter("SetupExe", Process.GetCurrentProcess().MainModule.FileName);
                    ps.AddParameter("Version", Version);
                    if (uninstall) ps.AddParameter("Uninstall");
                    if (startWithWindows) ps.AddParameter("StartWithWindows");
                    if (launch) ps.AddParameter("Launch");
                    if (update) ps.AddParameter("Update");
                    foreach (PSObject o in ps.Invoke())
                    {
                        string line = o == null ? "" : o.ToString();
                        lines.AppendLine(line);
                        if (line.StartsWith("ERROR", StringComparison.OrdinalIgnoreCase)) ok = false;
                    }
                    foreach (ErrorRecord e in ps.Streams.Error) { lines.AppendLine("ERROR: " + e); ok = false; }
                }
            }
        }
        catch (Exception ex)
        {
            lines.AppendLine("ERROR: " + ex.Message);
            ok = false;
        }
        finally
        {
            try { Directory.Delete(work, true); } catch { }
        }
        log = lines.ToString().Trim();
        return ok;
    }

    // Test aid: draws the setup window to a .png without showing it or installing anything.
    static int Snapshot(string png)
    {
        using (SetupForm f = new SetupForm())
        {
            CreateHandles(f);
            f.PerformLayout();
            using (Bitmap bmp = new Bitmap(f.Width, f.Height))
            {
                f.DrawToBitmap(bmp, new Rectangle(0, 0, f.Width, f.Height));
                bmp.Save(png, System.Drawing.Imaging.ImageFormat.Png);
            }
        }
        return 0;
    }

    static void CreateHandles(Control c)
    {
        IntPtr h = c.Handle;
        foreach (Control child in c.Controls) CreateHandles(child);
    }
}

class SetupForm : Form
{
    readonly CheckBox chkStartup;
    readonly CheckBox chkLaunch;
    readonly Button btnInstall;
    readonly Button btnCancel;
    readonly Label status;

    public SetupForm()
    {
        bool installed = Directory.Exists(Setup.InstallDir);

        Text = Setup.AppName + " Setup";
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false;
        MinimizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        ClientSize = new Size(480, 262);
        Font = new Font("Segoe UI", 9f);
        Icon = Setup.LoadIcon(32);

        PictureBox pic = new PictureBox();
        pic.Image = Setup.LoadIcon(32).ToBitmap();
        pic.Location = new Point(20, 22);
        pic.Size = new Size(32, 32);

        Label title = new Label();
        title.Text = (installed ? "Update to " : "Install ") + Setup.AppName + " " + Setup.Version;
        title.Font = new Font("Segoe UI Semibold", 13f);
        title.Location = new Point(64, 20);
        title.AutoSize = true;

        Label body = new Label();
        body.Text = "Caps how fast other apps can upload while you game, so your game always has room. " +
                    "It uses Windows' built-in traffic rules, with no drivers.\n\nInstalls to " + Setup.InstallDir + ".";
        body.Location = new Point(64, 56);
        body.Size = new Size(400, 72);

        chkStartup = new CheckBox();
        chkStartup.Text = "Start with Windows (sits in the system tray)";
        chkStartup.Checked = true;
        chkStartup.Location = new Point(64, 134);
        chkStartup.AutoSize = true;

        chkLaunch = new CheckBox();
        chkLaunch.Text = "Open " + Setup.AppName + " when setup finishes";
        chkLaunch.Checked = true;
        chkLaunch.Location = new Point(64, 160);
        chkLaunch.AutoSize = true;

        status = new Label();
        status.Location = new Point(64, 192);
        status.Size = new Size(400, 22);
        status.ForeColor = Color.DimGray;

        btnInstall = new Button();
        btnInstall.Text = installed ? "Update" : "Install";
        btnInstall.Location = new Point(290, 222);
        btnInstall.Size = new Size(85, 28);
        btnInstall.Click += delegate { StartInstall(); };

        btnCancel = new Button();
        btnCancel.Text = "Cancel";
        btnCancel.Location = new Point(381, 222);
        btnCancel.Size = new Size(85, 28);
        btnCancel.Click += delegate { Close(); };

        AcceptButton = btnInstall;
        CancelButton = btnCancel;
        Controls.AddRange(new Control[] { pic, title, body, chkStartup, chkLaunch, status, btnInstall, btnCancel });
    }

    void StartInstall()
    {
        btnInstall.Enabled = false;
        btnCancel.Enabled = false;
        chkStartup.Enabled = false;
        chkLaunch.Enabled = false;
        status.ForeColor = Color.DimGray;
        status.Text = "Installing...";
        bool startup = chkStartup.Checked;
        bool launch = chkLaunch.Checked;
        Thread t = new Thread(() =>
        {
            string log;
            bool ok = Setup.RunInstaller(false, startup, launch, false, out log);
            BeginInvoke((Action)(() => Finish(ok, log, startup)));
        });
        t.IsBackground = true;
        t.Start();
    }

    void Finish(bool ok, string log, bool startup)
    {
        btnInstall.Visible = false;
        btnCancel.Text = "Close";
        btnCancel.Enabled = true;
        AcceptButton = btnCancel;
        if (ok)
        {
            status.ForeColor = Color.ForestGreen;
            status.Text = "Done. " + Setup.AppName + " is in your Start menu" + (startup ? " and starts with Windows." : ".");
        }
        else
        {
            status.ForeColor = Color.DarkRed;
            status.Text = "Setup hit a problem.";
            MessageBox.Show(this, log, Setup.AppName + " Setup", MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
    }
}
'@

function Set-Version([string]$Code) { $Code.Replace('@@FILEVERSION@@', $fileVersion).Replace('@@VERSION@@', $version) }

# The app exe also gets the live-speed helpers (src\NetMonitor.cs) built in.
$helpers = Get-Content -LiteralPath (Join-Path $src 'NetMonitor.cs') -Raw
Invoke-Compile @((Set-Version $appCode), $helpers) $appExe @()
$payload = @($appExe) + @('ThrottleTrayLite.ps1', 'ThrottleTrayLite.ico', 'NetMonitor.cs', 'Install.ps1' | ForEach-Object { Join-Path $src $_ })
Invoke-Compile (Set-Version $setupCode) $setupExe $payload
