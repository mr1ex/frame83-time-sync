<# :
@echo off
set "F83=%~f0"
powershell -NoProfile -ExecutionPolicy Bypass -Command "iex (Get-Content -LiteralPath $env:F83 -Raw -Encoding UTF8)"
pause
exit /b
#>
$ErrorActionPreference = 'Stop'

$source = @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using Microsoft.Win32.SafeHandles;

static class Frame83
{
    [StructLayout(LayoutKind.Sequential)]
    struct Caps
    {
        public ushort Usage, UsagePage, InLen, OutLen, FeatureLen;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 27)]
        public ushort[] Rest;
    }

    [DllImport("hid.dll")] static extern void HidD_GetHidGuid(out Guid g);
    [DllImport("hid.dll")] static extern bool HidD_GetPreparsedData(SafeFileHandle h, out IntPtr p);
    [DllImport("hid.dll")] static extern bool HidD_FreePreparsedData(IntPtr p);
    [DllImport("hid.dll")] static extern int HidP_GetCaps(IntPtr p, out Caps c);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    static extern int CM_Get_Device_Interface_List_Size(out int len, ref Guid g, string id, int flags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    static extern int CM_Get_Device_Interface_List(ref Guid g, string id, char[] buf, int len, int flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr sec,
                                            uint disposition, uint flags, IntPtr template);

    static void Exchange(FileStream s, byte[] packet)
    {
        s.Write(packet, 0, packet.Length);
        s.Flush();
        byte[] reply = new byte[65];
        for (int i = 0; i < 8; i++)   // skip unrelated reports
        {
            var read = s.ReadAsync(reply, 0, reply.Length);
            if (!read.Wait(1000)) break;
            if (reply[1] == 0x55 && reply[2] == packet[2]) return;
        }
        throw new IOException("Keyboard did not reply");
    }

    // Returns null if the keyboard is not found
    static FileStream Open()
    {
        Guid g;
        HidD_GetHidGuid(out g);
        int len;
        if (CM_Get_Device_Interface_List_Size(out len, ref g, null, 0) != 0) return null;
        char[] buf = new char[len];
        if (CM_Get_Device_Interface_List(ref g, null, buf, len, 0) != 0) return null;

        foreach (string path in new string(buf).Split(new char[] { '\0' }, StringSplitOptions.RemoveEmptyEntries))
        {
            if (path.ToLower().IndexOf("vid_0c45&pid_80f4&mi_02") < 0) continue;
            SafeFileHandle h = CreateFile(path, 0xC0000000, 3, IntPtr.Zero, 3, 0x40000000, IntPtr.Zero);
            if (h.IsInvalid) continue;

            IntPtr p;
            Caps c = new Caps();
            if (HidD_GetPreparsedData(h, out p)) { HidP_GetCaps(p, out c); HidD_FreePreparsedData(p); }
            if (c.OutLen != 65 || c.InLen != 65) { h.Close(); continue; }
            return new FileStream(h, FileAccess.ReadWrite, 65, true);
        }
        return null;
    }

    static void Hello(FileStream s)
    {
        // byte 0 is the HID report ID, the rest is exactly what FrameSync sends
        byte[] hello = new byte[65];
        hello[1] = 0xAA; hello[2] = 0x10; hello[3] = 0x30; hello[7] = 0x01;
        Exchange(s, hello);
    }

    static void SendTime(FileStream s)
    {
        DateTime t = DateTime.Now;
        byte[] time = new byte[65];
        byte[] head = { 0xAA, 0x34, 0x18, 0, 0, 0, 0x01, 0, 0x5A, 0x01, 0x5A,
                        (byte)(t.Year % 100), (byte)t.Month, (byte)t.Day,
                        (byte)t.Hour, (byte)t.Minute, (byte)t.Second };
        Array.Copy(head, 0, time, 1, head.Length);
        Exchange(s, time);
    }

    // "once": send the time one time and report the result as exit code
    static int Main(string[] args)
    {
        if (args.Length > 0 && args[0] == "once")
        {
            try
            {
                using (FileStream s = Open())
                {
                    if (s == null) return 1;
                    Hello(s);
                    SendTime(s);
                    return 0;
                }
            }
            catch { return 2; }
        }

        bool first;
        using (Mutex mutex = new Mutex(true, "Frame83TimeExe", out first))
        {
            if (!first) return 0;
            FileStream s = null;
            long sent = 0;        // minute that is on the screen now
            int ticks = 0;
            while (true)
            {
                int pause = 0;
                try
                {
                    // every 3 seconds check that the keyboard is still plugged in (no data is sent to it)
                    if (s != null && ++ticks % 3 == 0)
                    {
                        using (FileStream probe = Open())
                        {
                            if (probe == null) { s.Dispose(); s = null; }
                        }
                    }
                    if (s == null)
                    {
                        s = Open();
                        if (s != null) { sent = 0; Hello(s); }
                    }
                    if (s == null) pause = 5000;
                    else
                    {
                        long minute = DateTime.Now.Ticks / TimeSpan.TicksPerMinute;
                        if (minute != sent) { SendTime(s); sent = minute; }
                    }
                }
                catch
                {
                    if (s != null) { try { s.Dispose(); } catch { } s = null; }
                }
                Thread.Sleep(pause > 0 ? pause : 1005 - DateTime.Now.Millisecond);
            }
        }
    }
}
'@

$dir = Join-Path $env:LOCALAPPDATA 'Frame83Time'
$exe = Join-Path $dir 'Frame83Time.exe'
$link = Join-Path ([Environment]::GetFolderPath('Startup')) 'Frame83Time.lnk'

# stop running copies, including older PowerShell versions of this program
function Stop-Background {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='Frame83Time.exe'" |
        Where-Object { $_.Name -eq 'Frame83Time.exe' -or ($_.ProcessId -ne $PID -and $_.CommandLine -like '*F83LOOP=*') } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 700
}

$answer = Read-Host "y - установить и включить синхронизацию, n - выключить и удалить"
try {
    if ($answer -eq 'y') {
        Stop-Background
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Remove-Item -LiteralPath $exe, (Join-Path $dir 'frame83-time.bat') -ErrorAction SilentlyContinue
        Add-Type -TypeDefinition $source -OutputAssembly $exe -OutputType WindowsApplication

        $result = (Start-Process -FilePath $exe -ArgumentList 'once' -Wait -PassThru).ExitCode
        if ($result -eq 1) { Write-Host "Клавиатура не найдена. Подключите её кабелем и запустите файл снова." -ForegroundColor Red; return }
        if ($result -ne 0) { Write-Host "Клавиатура не ответила. Закройте FrameSync и запустите файл снова." -ForegroundColor Red; return }

        $shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut($link)
        $shortcut.TargetPath = $exe
        $shortcut.Save()
        Start-Process -FilePath $exe
        Write-Host "Готово: синхронизация работает и будет включаться вместе с Windows." -ForegroundColor Green
    } elseif ($answer -eq 'n') {
        Stop-Background
        Remove-Item -LiteralPath $link -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "Синхронизация выключена и удалена."
    }
} catch {
    Write-Host "Ошибка: $($_.Exception.Message)" -ForegroundColor Red
}
