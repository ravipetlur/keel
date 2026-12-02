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
public static class KeelCred {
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
  public static int Put(string target, string user, string comment, byte[] blob) {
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
  public static int Get(string target, out byte[] blob) {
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

  public static int Del(string target) {
    return CredDeleteW(target, 1, 0) ? 0 : Marshal.GetLastWin32Error();
  }
}
'@ | Out-Null

$utf8 = New-Object System.Text.UTF8Encoding($false)
$out = New-Object System.IO.StreamWriter([Console]::OpenStandardOutput(), $utf8)
$out.NewLine = "`n"
$out.AutoFlush = $true

function Same([byte[]]$a, [byte[]]$b) {
  if ($a.Length -ne $b.Length) { return $false }
  for ($i = 0; $i -lt $a.Length; $i++) { if ($a[$i] -ne $b[$i]) { return $false } }
  return $true
}

function Handle([string]$line) {
  $f = $line.TrimEnd("`r").Split("`t")
  $target = 'keel:' + $f[1]
  switch ($f[0]) {
    'put' {
      $label = $utf8.GetString([Convert]::FromBase64String($f[2]))
      $blob = [Convert]::FromBase64String($f[3])
      if ($blob.Length -gt 2560) { return 'err too-big' }
      $rc = [KeelCred]::Put($target, $f[1], $label, $blob)
      if ($rc -ne 0) { return "err write-failed-$rc" }
      # Read back and compare, so a failed update over an old credential is never "ok".
      [byte[]]$back = $null
      $rc = [KeelCred]::Get($target, [ref]$back)
      if ($rc -ne 0 -or -not (Same $blob $back)) { return 'err verify-failed' }
      return 'ok'
    }
    'get' {
      [byte[]]$blob = $null
      $rc = [KeelCred]::Get($target, [ref]$blob)
      if ($rc -eq 1168) { return 'missing' }
      if ($rc -ne 0) { return "err read-failed-$rc" }
      return 'val ' + [Convert]::ToBase64String($blob)
    }
    'del' {
      $rc = [KeelCred]::Del($target)
      if ($rc -eq 0) { return 'ok' }
      if ($rc -eq 1168) { return 'missing' }
      return "err delete-failed-$rc"
    }
    'has' {
      [byte[]]$blob = $null
      $rc = [KeelCred]::Get($target, [ref]$blob)
      if ($rc -eq 0) { return 'yes' }
      return 'no'
    }
    default { return 'err unknown-op' }
  }
}

while ($null -ne ($line = [Console]::In.ReadLine())) {
  try { $resp = Handle $line }
  catch { $resp = 'err ' + $_.Exception.GetType().Name }
  $out.WriteLine([string]$resp)
}
