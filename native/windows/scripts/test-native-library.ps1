param([Parameter(Mandatory = $true)] [string] $Library)

$ErrorActionPreference = 'Stop'
if (-not [Environment]::Is64BitProcess) { throw 'Run the native library check in 64-bit PowerShell.' }
if (-not ('DeskFuseNativeLoadCheck' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
public static class DeskFuseNativeLoadCheck {
    const uint SearchDllLoadDir = 0x100, SearchSystem32 = 0x800;
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr LoadLibraryEx(string path, IntPtr file, uint flags);
    [DllImport("kernel32.dll")]
    static extern bool FreeLibrary(IntPtr module);
    public static void Verify(string path) {
        var module = LoadLibraryEx(path, IntPtr.Zero, SearchDllLoadDir | SearchSystem32);
        if (module == IntPtr.Zero) {
            int error = Marshal.GetLastWin32Error();
            throw new Win32Exception(error, "Cannot load " + path + " (Win32 " + error +
                "). Ensure dependencies are linked statically or included in the app directory.");
        }
        FreeLibrary(module);
    }
}
'@
}
[DeskFuseNativeLoadCheck]::Verify((Get-Item -LiteralPath $Library).FullName)
Write-Output 'Native core load check passed.'
