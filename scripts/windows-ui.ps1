param(
  [Parameter(Mandatory = $true)]
  [ValidateSet('screenshot', 'list-windows', 'window-action', 'input', 'clipboard-get', 'clipboard-set')]
  [string]$Mode,

  [string]$DataBase64 = '',
  [string]$OutputPath = ''
)

$ErrorActionPreference = 'Stop'
$OutputEncoding = [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()

Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class LocalWindowsBridge
{
    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    private struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    public sealed class WindowInfo
    {
        public long handle { get; set; }
        public string title { get; set; }
        public int processId { get; set; }
        public bool visible { get; set; }
        public bool minimized { get; set; }
        public int left { get; set; }
        public int top { get; set; }
        public int width { get; set; }
        public int height { get; set; }
    }

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int maxCount);

    [DllImport("user32.dll")]
    private static extern int GetWindowTextLength(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool ShowWindow(IntPtr hWnd, int command);

    [DllImport("user32.dll")]
    private static extern bool PostMessage(IntPtr hWnd, uint message, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll")]
    public static extern bool SetCursorPos(int x, int y);

    [DllImport("user32.dll")]
    public static extern void mouse_event(uint flags, uint dx, uint dy, int data, UIntPtr extraInfo);

    [DllImport("user32.dll")]
    public static extern void keybd_event(byte virtualKey, byte scanCode, uint flags, UIntPtr extraInfo);

    public static WindowInfo[] ListWindows(bool includeHidden)
    {
        var windows = new List<WindowInfo>();
        EnumWindows((hWnd, lParam) =>
        {
            bool visible = IsWindowVisible(hWnd);
            int length = GetWindowTextLength(hWnd);
            if ((!includeHidden && !visible) || length == 0)
            {
                return true;
            }

            var title = new StringBuilder(length + 1);
            GetWindowText(hWnd, title, title.Capacity);
            uint processId;
            GetWindowThreadProcessId(hWnd, out processId);
            RECT rect;
            GetWindowRect(hWnd, out rect);
            windows.Add(new WindowInfo
            {
                handle = hWnd.ToInt64(),
                title = title.ToString(),
                processId = (int)processId,
                visible = visible,
                minimized = IsIconic(hWnd),
                left = rect.Left,
                top = rect.Top,
                width = Math.Max(0, rect.Right - rect.Left),
                height = Math.Max(0, rect.Bottom - rect.Top)
            });
            return true;
        }, IntPtr.Zero);
        return windows.ToArray();
    }

    public static bool WindowAction(long handle, string action)
    {
        var hWnd = new IntPtr(handle);
        switch (action.ToLowerInvariant())
        {
            case "focus":
                ShowWindow(hWnd, 9);
                return SetForegroundWindow(hWnd);
            case "minimize":
                return ShowWindow(hWnd, 6);
            case "maximize":
                return ShowWindow(hWnd, 3);
            case "restore":
                return ShowWindow(hWnd, 9);
            case "close":
                return PostMessage(hWnd, 0x0010, IntPtr.Zero, IntPtr.Zero);
            default:
                throw new ArgumentException("Unsupported window action: " + action);
        }
    }
}
'@

function Get-InputData {
  if ([string]::IsNullOrWhiteSpace($DataBase64)) {
    return [pscustomobject]@{}
  }
  $json = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($DataBase64))
  return $json | ConvertFrom-Json
}

function Get-VirtualKey([string]$Name) {
  $upper = $Name.ToUpperInvariant()
  $known = @{
    CTRL = 0x11; CONTROL = 0x11; SHIFT = 0x10; ALT = 0x12; WIN = 0x5B
    ENTER = 0x0D; TAB = 0x09; ESC = 0x1B; ESCAPE = 0x1B; SPACE = 0x20
    BACKSPACE = 0x08; DELETE = 0x2E; INSERT = 0x2D; HOME = 0x24; END = 0x23
    PAGEUP = 0x21; PAGEDOWN = 0x22; UP = 0x26; DOWN = 0x28; LEFT = 0x25; RIGHT = 0x27
  }
  if ($known.ContainsKey($upper)) {
    return [int]$known[$upper]
  }
  if ($upper -match '^F([1-9]|1[0-9]|2[0-4])$') {
    return 0x6F + [int]$Matches[1]
  }
  if ($upper.Length -eq 1) {
    return [int][char]$upper
  }
  throw "Unsupported key: $Name"
}

function Invoke-KeyDown([int]$Code) {
  [LocalWindowsBridge]::keybd_event([byte]$Code, 0, 0, [UIntPtr]::Zero)
}

function Invoke-KeyUp([int]$Code) {
  [LocalWindowsBridge]::keybd_event([byte]$Code, 0, 2, [UIntPtr]::Zero)
}

$data = Get-InputData

switch ($Mode) {
  'screenshot' {
    if ([string]::IsNullOrWhiteSpace($OutputPath)) {
      throw 'OutputPath is required for screenshot mode.'
    }
    $capture = if ($data.capture) { [string]$data.capture } else { 'virtual' }
    $bounds = if ($capture -eq 'primary') {
      [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    } else {
      [System.Windows.Forms.SystemInformation]::VirtualScreen
    }
    $bitmap = [System.Drawing.Bitmap]::new($bounds.Width, $bounds.Height)
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    try {
      $graphics.CopyFromScreen($bounds.Left, $bounds.Top, 0, 0, $bounds.Size)
      $bitmap.Save($OutputPath, [System.Drawing.Imaging.ImageFormat]::Png)
    } finally {
      $graphics.Dispose()
      $bitmap.Dispose()
    }
    [pscustomobject]@{
      path = $OutputPath
      left = $bounds.Left
      top = $bounds.Top
      width = $bounds.Width
      height = $bounds.Height
      capture = $capture
    } | ConvertTo-Json -Compress
  }

  'list-windows' {
    $includeHidden = [bool]$data.includeHidden
    @([LocalWindowsBridge]::ListWindows($includeHidden)) | ConvertTo-Json -Compress -Depth 5
  }

  'window-action' {
    $ok = [LocalWindowsBridge]::WindowAction([long]$data.handle, [string]$data.action)
    [pscustomobject]@{ ok = $ok; handle = [long]$data.handle; action = [string]$data.action } |
      ConvertTo-Json -Compress
  }

  'input' {
    $completed = 0
    foreach ($action in @($data.actions)) {
      switch ([string]$action.type) {
        'move' {
          if (-not [LocalWindowsBridge]::SetCursorPos([int]$action.x, [int]$action.y)) {
            throw 'SetCursorPos failed.'
          }
        }
        'click' {
          if ($null -ne $action.x -and $null -ne $action.y) {
            [LocalWindowsBridge]::SetCursorPos([int]$action.x, [int]$action.y) | Out-Null
          }
          $button = if ($action.button) { [string]$action.button } else { 'left' }
          $down = switch ($button) { 'right' { 0x0008 } 'middle' { 0x0020 } default { 0x0002 } }
          $up = switch ($button) { 'right' { 0x0010 } 'middle' { 0x0040 } default { 0x0004 } }
          [LocalWindowsBridge]::mouse_event($down, 0, 0, 0, [UIntPtr]::Zero)
          [LocalWindowsBridge]::mouse_event($up, 0, 0, 0, [UIntPtr]::Zero)
        }
        'double_click' {
          if ($null -ne $action.x -and $null -ne $action.y) {
            [LocalWindowsBridge]::SetCursorPos([int]$action.x, [int]$action.y) | Out-Null
          }
          1..2 | ForEach-Object {
            [LocalWindowsBridge]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
            [LocalWindowsBridge]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
            Start-Sleep -Milliseconds 80
          }
        }
        'scroll' {
          [LocalWindowsBridge]::mouse_event(0x0800, 0, 0, [int]$action.delta, [UIntPtr]::Zero)
        }
        'key' {
          $code = Get-VirtualKey ([string]$action.key)
          Invoke-KeyDown $code
          Start-Sleep -Milliseconds 35
          Invoke-KeyUp $code
        }
        'hotkey' {
          $codes = @($action.keys | ForEach-Object { Get-VirtualKey ([string]$_) })
          foreach ($code in $codes) { Invoke-KeyDown $code }
          Start-Sleep -Milliseconds 50
          [array]::Reverse($codes)
          foreach ($code in $codes) { Invoke-KeyUp $code }
        }
        'type_text' {
          [System.Windows.Forms.Clipboard]::SetText([string]$action.text)
          Invoke-KeyDown 0x11
          Invoke-KeyDown 0x56
          Start-Sleep -Milliseconds 40
          Invoke-KeyUp 0x56
          Invoke-KeyUp 0x11
        }
        'wait' {
          Start-Sleep -Milliseconds ([Math]::Max(0, [Math]::Min(60000, [int]$action.milliseconds)))
        }
        default {
          throw "Unsupported input action: $($action.type)"
        }
      }
      $completed++
    }
    [pscustomobject]@{ ok = $true; actionsCompleted = $completed } | ConvertTo-Json -Compress
  }

  'clipboard-get' {
    [pscustomobject]@{ text = [System.Windows.Forms.Clipboard]::GetText() } | ConvertTo-Json -Compress
  }

  'clipboard-set' {
    [System.Windows.Forms.Clipboard]::SetText([string]$data.text)
    [pscustomobject]@{ ok = $true; characters = ([string]$data.text).Length } | ConvertTo-Json -Compress
  }
}
