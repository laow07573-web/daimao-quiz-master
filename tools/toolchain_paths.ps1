# 猫卷 · 工具链路径解析（被其它脚本 dot-source，不单独运行）
#
# 为什么存在：以前各脚本把本机路径写死（JDK / Inno Setup / dart.exe /
# git-credential-manager.exe 的绝对路径），换台机器就静默走错路径、或者干脆失败在别处。
# 这里统一成同一个解析顺序：
#
#   环境变量 → PATH（Get-Command）→ 仓库内已有的登记（android\local.properties）
#            → 常见安装位置
#
# 全部落空时 **抛错**（fail-fast），错误信息里写明「怎么修」，绝不静默用错路径。
#
# 可用的环境变量（都有更通用的等价名，见各函数）：
#   MAOJUAN_FLUTTER_SDK / FLUTTER_ROOT          Flutter SDK 根目录
#   MAOJUAN_JAVA_HOME / JAVA_HOME               JDK 根目录
#   MAOJUAN_ANDROID_SDK / ANDROID_SDK_ROOT      Android SDK 根目录
#   MAOJUAN_ISCC / INNO_SETUP_ISCC              Inno Setup 的 ISCC.exe
#   MAOJUAN_GCM / GIT_CREDENTIAL_MANAGER        git-credential-manager.exe
#
# 用法（在脚本里）：
#   . (Join-Path $PSScriptRoot 'toolchain_paths.ps1')
#   $JAVA = Resolve-MaoJuanJava

$MaoJuanToolchainDir = $PSScriptRoot                              # <repo>\tools
$MaoJuanRepoRoot     = Split-Path -Parent $MaoJuanToolchainDir    # <repo>

function Get-MaoJuanLocalProperty {
    <# 读 android\local.properties 里的一个键（flutter 工具维护，含 sdk.dir / flutter.sdk）。
       值里的反斜杠是转义过的，这里还原。找不到返回 $null。 #>
    param([Parameter(Mandatory = $true)][string]$Key)
    $file = Join-Path $MaoJuanRepoRoot 'android\local.properties'
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    foreach ($line in [System.IO.File]::ReadAllLines($file)) {
        if ($line -match ('^\s*' + [regex]::Escape($Key) + '\s*=\s*(.+?)\s*$')) {
            return ($matches[1] -replace '\\\\', '\')
        }
    }
    return $null
}

function Resolve-MaoJuanFlutterSdk {
    foreach ($c in @($env:MAOJUAN_FLUTTER_SDK, $env:FLUTTER_ROOT, $env:FLUTTER_SDK)) {
        if ($c -and (Test-Path (Join-Path $c 'bin'))) { return (Resolve-Path $c).Path }
    }
    $cmd = Get-Command flutter -ErrorAction SilentlyContinue
    if ($cmd) {
        $bin = Split-Path -Parent $cmd.Source          # <sdk>\bin
        $sdk = Split-Path -Parent $bin
        if (Test-Path (Join-Path $sdk 'bin')) { return $sdk }
    }
    $lp = Get-MaoJuanLocalProperty 'flutter.sdk'
    if ($lp -and (Test-Path (Join-Path $lp 'bin'))) { return (Resolve-Path $lp).Path }
    throw ('找不到 Flutter SDK。三种修法任选：' +
           '① 把 <sdk>\bin 加进 PATH；② 设置 $env:MAOJUAN_FLUTTER_SDK=<sdk 根>（或 $env:FLUTTER_ROOT）；' +
           '③ 在 android\local.properties 里写 flutter.sdk=<sdk 根>。')
}

function Resolve-MaoJuanDart {
    $sdk = Resolve-MaoJuanFlutterSdk
    $dart = Join-Path $sdk 'bin\cache\dart-sdk\bin\dart.exe'
    if (Test-Path $dart) { return $dart }
    throw ("找不到 dart.exe（期望：$dart）。Flutter SDK 可能还没把 dart 缓存下来，" +
           '先跑一次 `flutter --version` 再重试。')
}

function Resolve-MaoJuanJavaHome {
    foreach ($c in @($env:MAOJUAN_JAVA_HOME, $env:JAVA_HOME)) {
        if ($c -and (Test-Path (Join-Path $c 'bin\java.exe'))) { return (Resolve-Path $c).Path }
    }
    $cmd = Get-Command java -ErrorAction SilentlyContinue
    if ($cmd) {
        $bin = Split-Path -Parent $cmd.Source
        if ((Split-Path -Leaf $bin) -eq 'jre') { $bin = Split-Path -Parent $bin }
        return (Split-Path -Parent $bin)
    }
    $cands = @(
        (Join-Path $env:ProgramFiles 'Android\Android Studio\jbr'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Android Studio\jbr'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Android Studio\jre')
    )
    foreach ($c in $cands) {
        if ($c -and (Test-Path (Join-Path $c 'bin\java.exe'))) { return $c }
    }
    throw ('找不到 JDK。三种修法任选：' +
           '① 设置 $env:JAVA_HOME=<JDK 根>；② 把 <JDK>\bin 加进 PATH；' +
           '③ 装 Android Studio（自带 jbr）。')
}

function Resolve-MaoJuanJava {
    $java = Join-Path (Resolve-MaoJuanJavaHome) 'bin\java.exe'
    if (Test-Path $java) { return $java }
    throw ("JDK 目录里没有 java.exe：$java")
}

function Resolve-MaoJuanKeytool {
    $keytool = Join-Path (Resolve-MaoJuanJavaHome) 'bin\keytool.exe'
    if (Test-Path $keytool) { return $keytool }
    throw ("JDK 目录里没有 keytool.exe：$keytool（需要完整 JDK，不是只有 JRE）")
}

function Resolve-MaoJuanAndroidSdk {
    foreach ($c in @($env:MAOJUAN_ANDROID_SDK, $env:ANDROID_SDK_ROOT, $env:ANDROID_HOME)) {
        if ($c -and (Test-Path $c)) { return (Resolve-Path $c).Path }
    }
    $lp = Get-MaoJuanLocalProperty 'sdk.dir'
    if ($lp -and (Test-Path $lp)) { return (Resolve-Path $lp).Path }
    $guess = Join-Path $env:LOCALAPPDATA 'Android\Sdk'
    if (Test-Path $guess) { return $guess }
    throw ('找不到 Android SDK。三种修法任选：' +
           '① 设置 $env:ANDROID_SDK_ROOT=<sdk 根>（或 $env:ANDROID_HOME）；' +
           '② 在 android\local.properties 里写 sdk.dir=<sdk 根>；' +
           '③ 用 Android Studio 装 SDK 到默认位置。')
}

function Resolve-MaoJuanInnoSetupCompiler {
    <# Inno Setup 的编译器 ISCC.exe：Windows 安装包（*.windows-setup.exe）由它产出。 #>
    foreach ($c in @($env:MAOJUAN_ISCC, $env:INNO_SETUP_ISCC)) {
        if ($c -and (Test-Path $c)) { return (Resolve-Path $c).Path }
    }
    $cmd = Get-Command ISCC -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $cands = @(
        (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
        (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe')
    )
    foreach ($c in $cands) {
        if ($c -and (Test-Path $c)) { return $c }
    }
    throw ('找不到 Inno Setup 的 ISCC.exe（Windows 安装包编译器）。修法：' +
           '装 Inno Setup 6，或把 ISCC.exe 加进 PATH，或设置 $env:MAOJUAN_ISCC=<ISCC.exe 全路径>。')
}

function Resolve-MaoJuanGitCredentialManager {
    <# git-credential-manager.exe：sync/deploy 脚本用它做非交互推送。
       找不到时返回 $null（调用方自己决定回退策略），不抛错。 #>
    foreach ($c in @($env:MAOJUAN_GCM, $env:GIT_CREDENTIAL_MANAGER)) {
        if ($c -and (Test-Path $c)) { return (Resolve-Path $c).Path }
    }
    $cmd = Get-Command git-credential-manager -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $execPath = (& git --exec-path 2>$null | Select-Object -First 1)
    if ($execPath) {
        # git --exec-path = <git>\mingw64\libexec\git-core → 往上是 <git>\mingw64\bin\
        foreach ($rel in @('..\..\bin\git-credential-manager.exe', '..\..\..\bin\git-credential-manager.exe')) {
            $cand = Join-Path $execPath $rel
            if (Test-Path $cand) { return (Resolve-Path $cand).Path }
        }
    }
    return $null
}
