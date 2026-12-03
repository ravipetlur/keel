# keel-secret Windows store. Runs under Windows PowerShell 5.1:
#   powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File store.ps1
# Reads one request per line on stdin (TAB-separated; labels and values are base64 of UTF-8)
# and writes exactly one response line per request:
#   put ACCOUNT LABEL_B64 VALUE_B64 -> ok | err too-big | err <code>
#   get ACCOUNT                     -> val VALUE_B64 | missing
#   del ACCOUNT                     -> ok | missing
#   has ACCOUNT                     -> yes | no
#   ask PROMPT_B64                  -> val VALUE_B64 | cancelled | timeout | headless
#                                      | err dialog-unavailable (the dialog code did not compile or load)
#     (a password dialog; compiled only when an ask arrives; the value stays inside C#)
# Credentials are generic, persisted per machine, target "keel:<account>". Error text never
# includes request contents.
$ErrorActionPreference = 'Stop'

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class KeelStore {
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  public struct CREDENTIAL {
    public uint Flags;
    public uint Type;
    public string TargetName;
    public string Comment;
    public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
    public uint CredentialBlobSize;
    public IntPtr CredentialBlob;
    public uint Persist;
    public uint AttributeCount;
    public IntPtr Attributes;
    public string TargetAlias;
    public string UserName;
  }
  [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern bool CredWriteW(ref CREDENTIAL cred, uint flags);
  [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern bool CredReadW(string target, uint type, uint flags, out IntPtr cred);
  [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern bool CredDeleteW(string target, uint type, uint flags);
  [DllImport("advapi32.dll")]
  static extern void CredFree(IntPtr buffer);

  // 0 on success, else the Win32 error code.
  static int Put(string target, string user, string comment, byte[] blob) {
    IntPtr mem = Marshal.AllocHGlobal(blob.Length == 0 ? 1 : blob.Length);
    try {
      Marshal.Copy(blob, 0, mem, blob.Length);
      CREDENTIAL c = new CREDENTIAL();
      c.Type = 1;
      c.TargetName = target;
      c.Comment = comment;
      c.CredentialBlobSize = (uint)blob.Length;
      c.CredentialBlob = mem;
      c.Persist = 2;
      c.UserName = user;
      return CredWriteW(ref c, 0) ? 0 : Marshal.GetLastWin32Error();
    } finally {
      byte[] zero = new byte[blob.Length];
      Marshal.Copy(zero, 0, mem, blob.Length);
      Marshal.FreeHGlobal(mem);
    }
  }

  // 0 on success (blob set), else the Win32 error code (1168 = not found).
  static int Get(string target, out byte[] blob) {
    blob = null;
    IntPtr p;
    if (!CredReadW(target, 1, 0, out p)) return Marshal.GetLastWin32Error();
    try {
      CREDENTIAL c = (CREDENTIAL)Marshal.PtrToStructure(p, typeof(CREDENTIAL));
      blob = new byte[c.CredentialBlobSize];
      if (blob.Length > 0) Marshal.Copy(c.CredentialBlob, blob, 0, blob.Length);
      return 0;
    } finally {
      CredFree(p);
    }
  }

  static int Del(string target) {
    return CredDeleteW(target, 1, 0) ? 0 : Marshal.GetLastWin32Error();
  }
  static bool Same(byte[] a, byte[] b) {
    if (a == null || b == null || a.Length != b.Length) return false;
    for (int i = 0; i < a.Length; i++) { if (a[i] != b[i]) return false; }
    return true;
  }

  // One request line in, one response line out. Never returns message text or request content.
  public static string Handle(string line) {
    byte[] blob = null;
    try {
      string[] f = line.TrimEnd('\r').Split('\t');
      string target = "keel:" + f[1];
      int rc;
      switch (f[0]) {
        case "put":
          string label = System.Text.Encoding.UTF8.GetString(Convert.FromBase64String(f[2]));
          if (label.Length > 256) label = label.Substring(0, 256);
          string user = f[1].Length > 512 ? f[1].Substring(0, 512) : f[1];
          blob = Convert.FromBase64String(f[3]);
          if (blob.Length > 2560) return "err too-big";
          rc = Put(target, user, label, blob);
          if (rc != 0) return "err write-failed-" + rc;
          byte[] back;
          rc = Get(target, out back);
          bool same = rc == 0 && Same(blob, back);
          if (back != null) Array.Clear(back, 0, back.Length);
          return same ? "ok" : "err verify-failed";
        case "get":
          rc = Get(target, out blob);
          if (rc == 1168) return "missing";
          if (rc != 0) return "err read-failed-" + rc;
          return "val " + Convert.ToBase64String(blob);
        case "has":
          rc = Get(target, out blob);
          return rc == 0 ? "yes" : "no";
        case "del":
          rc = Del(target);
          if (rc == 0) return "ok";
          if (rc == 1168) return "missing";
          return "err delete-failed-" + rc;
        default:
          return "err unknown-op";
      }
    } catch (Exception e) {
      return "err " + e.GetType().Name;
    } finally {
      if (blob != null) Array.Clear(blob, 0, blob.Length);
    }
  }
}
'@ | Out-Null

$utf8 = New-Object System.Text.UTF8Encoding($false)
$out = New-Object System.IO.StreamWriter([Console]::OpenStandardOutput(), $utf8)
$out.NewLine = "`n"
$out.AutoFlush = $true

# The password dialog is compiled on the first ask only, so put/get/del/has stay fast. It needs
# WinForms, which is why it is a separate Add-Type. Windows PowerShell's Add-Type treats compiler
# warnings as errors, so this C# (language version 5) must compile without any.
$script:dialogReady = $null
function Initialize-KeelDialog {
  if ($null -ne $script:dialogReady) { return }
  try {
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Threading;
using System.Windows.Forms;
public static class KeelDialog {
  // One "ask PROMPT_B64" line in, one response line out:
  //   val <base64 of UTF-8> | cancelled | timeout | headless
  // The typed value exists only in this method; it never goes through PowerShell.
  public static string Ask(string line) {
    try {
      if (Thread.CurrentThread.GetApartmentState() == ApartmentState.STA) return AskCore(line);
      // WinForms needs an STA thread; Windows PowerShell 5.1 is STA already, so this is a guard.
      string result = "headless";
      Thread t = new Thread(delegate() { result = AskCore(line); });
      t.SetApartmentState(ApartmentState.STA);
      t.Start();
      t.Join();
      return result;
    } catch (Exception) {
      return "headless";
    }
  }

  static string AskCore(string line) {
    try {
      if (!Environment.UserInteractive) return "headless";
      string[] f = line.TrimEnd('\r').Split('\t');
      string prompt = System.Text.Encoding.UTF8.GetString(Convert.FromBase64String(f[1]));
      bool timedOut = false;
      Application.EnableVisualStyles();
      using (Form form = new Form())
      using (Label label = new Label())
      using (TextBox box = new TextBox())
      using (Button ok = new Button())
      using (Button cancel = new Button())
      using (System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer()) {
        form.Text = "keel";
        form.FormBorderStyle = FormBorderStyle.FixedDialog;
        form.StartPosition = FormStartPosition.CenterScreen;
        form.MinimizeBox = false;
        form.MaximizeBox = false;
        form.ShowInTaskbar = true;
        form.TopMost = true;
        form.SuspendLayout();
        form.AutoScaleMode = AutoScaleMode.Dpi;
        form.AutoScaleDimensions = new SizeF(96F, 96F);
        label.Text = prompt.Replace("\r\n", "\n").Replace("\n", "\r\n");
        label.UseMnemonic = false;
        label.AutoSize = true;
        label.MaximumSize = new Size(396, 0);
        label.Location = new Point(12, 12);
        int labelH = label.GetPreferredSize(new Size(396, 0)).Height;
        int boxY = 12 + labelH + 12;
        box.UseSystemPasswordChar = true;
        box.SetBounds(12, boxY, 396, 24);
        ok.Text = "OK";
        ok.DialogResult = DialogResult.OK;
        ok.SetBounds(240, boxY + 38, 80, 28);
        cancel.Text = "Cancel";
        cancel.DialogResult = DialogResult.Cancel;
        cancel.SetBounds(328, boxY + 38, 80, 28);
        form.ClientSize = new Size(420, boxY + 38 + 28 + 12);
        form.Controls.Add(label);
        form.Controls.Add(box);
        form.Controls.Add(ok);
        form.Controls.Add(cancel);
        form.ResumeLayout(false);
        form.AcceptButton = ok;
        form.CancelButton = cancel;
        timer.Interval = 300000;
        timer.Tick += delegate { timedOut = true; timer.Stop(); form.Close(); };
        form.Shown += delegate { form.Activate(); box.Focus(); timer.Start(); };
        DialogResult r = form.ShowDialog();
        if (r == DialogResult.OK) {
          byte[] bytes = System.Text.Encoding.UTF8.GetBytes(box.Text);
          string resp = "val " + Convert.ToBase64String(bytes);
          Array.Clear(bytes, 0, bytes.Length);
          box.Text = "";
          return resp;
        }
        return timedOut ? "timeout" : "cancelled";
      }
    } catch (Exception) {
      return "headless";
    }
  }
}
'@ | Out-Null
    $script:dialogReady = $true
  } catch {
    $script:dialogReady = $false
  }
}

# All request handling is inside [KeelStore]::Handle / [KeelDialog]::Ask so no value passes through
# a PowerShell function parameter (module logging would record those). Under -File with redirected
# stdin the host delivers the lines as pipeline input, so read $input then; else read the console.
# The only thing PowerShell does with a line is a StartsWith test for the ask prefix.
if ($MyInvocation.ExpectingInput) {
  foreach ($line in $input) {
    if (([string]$line).StartsWith("ask`t")) {
      Initialize-KeelDialog
      if ($script:dialogReady) { $out.WriteLine([KeelDialog]::Ask([string]$line)) } else { $out.WriteLine("err dialog-unavailable") }
    } else { $out.WriteLine([KeelStore]::Handle([string]$line)) }
  }
} else {
  while ($null -ne ($line = [Console]::In.ReadLine())) {
    if ($line.StartsWith("ask`t")) {
      Initialize-KeelDialog
      if ($script:dialogReady) { $out.WriteLine([KeelDialog]::Ask($line)) } else { $out.WriteLine("err dialog-unavailable") }
    } else { $out.WriteLine([KeelStore]::Handle($line)) }
  }
}
