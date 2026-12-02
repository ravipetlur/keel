# keel-secret Windows store. Runs under Windows PowerShell 5.1:
#   powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File store.ps1
# Reads one request per line on stdin (TAB-separated; labels and values are base64 of UTF-8)
# and writes exactly one response line per request:
#   put ACCOUNT LABEL_B64 VALUE_B64 -> ok | err too-big | err <code>
#   get ACCOUNT                     -> val VALUE_B64 | missing
#   del ACCOUNT                     -> ok | missing
#   has ACCOUNT                     -> yes | no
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

# All request handling is inside [KeelStore]::Handle so no value passes through a PowerShell
# function parameter (module logging would record those). Under -File with redirected stdin the
# host delivers the lines as pipeline input, so read $input then; otherwise read the console.
if ($MyInvocation.ExpectingInput) {
  foreach ($line in $input) { $out.WriteLine([KeelStore]::Handle([string]$line)) }
} else {
  while ($null -ne ($line = [Console]::In.ReadLine())) { $out.WriteLine([KeelStore]::Handle($line)) }
}
