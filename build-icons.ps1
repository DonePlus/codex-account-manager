# Rebuild with Windows PowerShell -STA. Geometry is in 24-unit Waymark coordinates.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationCore,WindowsBase
$dir = Join-Path $PSScriptRoot 'icons'
[xml]$source = [IO.File]::ReadAllText("$dir\switch.svg")
$ink = [Windows.Media.BrushConverter]::new().ConvertFromString('#161A1C')
$yellow = [Windows.Media.BrushConverter]::new().ConvertFromString('#FFDF18')
function New-MarkPng([int]$Size) {
    $drawing = [Windows.Media.DrawingVisual]::new()
    $dc = $drawing.RenderOpen()
    if ($Size -le 20) {
        # Hand-tuned for the notification area. The shafts align to physical pixels.
        $dc.PushTransform([Windows.Media.ScaleTransform]::new($Size/16.0,$Size/16.0))
        $tile = 'M0 0H13L16 3V16H3L0 13Z'
        $lines = 'M3 8V5H13M10 2L13 5L10 8M13 8V11H3M6 8L3 11L6 14'
        $diamond = 'M8 6.3L9.7 8L8 9.7L6.3 8Z'
        $pen = [Windows.Media.Pen]::new($ink,1.8)
    } else {
        $dc.PushTransform([Windows.Media.ScaleTransform]::new($Size/28.0,$Size/28.0))
        $tile = 'M0 0H23L28 5V28H5L0 23Z'
        $lines = $source.svg.path[0].d
        $diamond = $source.svg.path[1].d
        $pen = [Windows.Media.Pen]::new($ink,2.4)
    }
    $pen.MiterLimit=3
    $dc.DrawGeometry($yellow,$null,[Windows.Media.Geometry]::Parse($tile))
    if ($Size -gt 20) { $dc.PushTransform([Windows.Media.TranslateTransform]::new(2,2)) }
    $dc.DrawGeometry($null,$pen,[Windows.Media.Geometry]::Parse($lines))
    $dc.DrawGeometry($ink,$null,[Windows.Media.Geometry]::Parse($diamond))
    $dc.Close()
    $bitmap = [Windows.Media.Imaging.RenderTargetBitmap]::new($Size,$Size,96,96,[Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($drawing)
    $encoder = [Windows.Media.Imaging.PngBitmapEncoder]::new()
    $encoder.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $stream = [IO.MemoryStream]::new()
    try { $encoder.Save($stream); return ,$stream.ToArray() } finally { $stream.Dispose() }
}
function Write-Icon($Name,$Sizes) {
    $ms = [IO.MemoryStream]::new()
    $writer = [IO.BinaryWriter]::new($ms)
    try {
        $writer.Write([uint16]0); $writer.Write([uint16]1); $writer.Write([uint16]$Sizes.Count)
        $offset = 6 + 16 * $Sizes.Count
        foreach ($size in $Sizes) {
            $writer.Write([byte]($size % 256)); $writer.Write([byte]($size % 256))
            $writer.Write([uint16]0); $writer.Write([uint16]1); $writer.Write([uint16]32)
            $writer.Write([int]$images[$size].Length); $writer.Write([int]$offset)
            $offset += $images[$size].Length
        }
        foreach ($size in $Sizes) { $writer.Write([byte[]]$images[$size]) }
        [IO.File]::WriteAllBytes("$dir\$Name.ico",$ms.ToArray())
    } finally { $writer.Dispose(); $ms.Dispose() }
}
$sizes = @(16,20,24,28,32,40,48,64,96,128,256)
$images = @{}
foreach ($size in $sizes) { $images[$size] = New-MarkPng $size }
Write-Icon 'manager' $sizes
Write-Icon 'tray' @(16,20,24,28,32,40,48,64)
[IO.File]::WriteAllBytes("$dir\manager.png",$images[256])
[IO.File]::WriteAllBytes("$dir\small.png",$images[16])