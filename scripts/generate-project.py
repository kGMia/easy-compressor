#!/usr/bin/env python3
"""Generate the small native app project; the core comes from the local Swift package."""
from pathlib import Path
import hashlib
root = Path(__file__).resolve().parent.parent
if list(root.glob("*.xcodeproj")):
    raise SystemExit("工程已由用户在 Xcode 中维护；禁止重生成覆盖。请增量修改现有 EasyCompressor.xcodeproj。")

def key(s):
    return hashlib.sha256(s.encode()).hexdigest()[:24].upper()

objects = []
def add(name, body):
    objects.append(f'{key(name)} = {{ {body} }};')
    return key(name)

files, builds = [], []
for file in sorted((root / 'Sources/CompressorApp').glob('*.swift')):
    ref = add(str(file.name), f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "Sources/CompressorApp/{file.name}"; sourceTree = "<group>";')
    files.append(ref)
    builds.append(add('build-'+file.name, f'isa = PBXBuildFile; fileRef = {ref};'))
product = add('product', 'isa = PBXFileReference; explicitFileType = wrapper.application; path = Compressor.app; sourceTree = BUILT_PRODUCTS_DIR;')
products = add('products', f'isa = PBXGroup; children = ({product},); name = Products; sourceTree = "<group>";')
main = add('main', f'isa = PBXGroup; children = ({",".join(files)},{products},); sourceTree = "<group>";')
pkg = add('package', 'isa = XCLocalSwiftPackageReference; relativePath = .;')
dep = add('dependency', f'isa = XCSwiftPackageProductDependency; package = {pkg}; productName = CompressorCore;')
framework = add('framework-build', f'isa = PBXBuildFile; productRef = {dep};')
phases = [add('sources', f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(builds)},); runOnlyForDeploymentPostprocessing = 0;'),
          add('frameworks', f'isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = ({framework},); runOnlyForDeploymentPostprocessing = 0;')]
configs = {}
for kind in ['project', 'target']:
    refs = []
    for name in ['Debug', 'Release']:
        settings = 'SDKROOT = macosx; MACOSX_DEPLOYMENT_TARGET = 27.0; SWIFT_VERSION = 6.0; CLANG_ENABLE_MODULES = YES;'
        if kind == 'target':
            settings += ' PRODUCT_NAME = Compressor; PRODUCT_BUNDLE_IDENTIFIER = studio.local.Compressor; INFOPLIST_FILE = Config/Info.plist; CODE_SIGN_STYLE = Automatic; ENABLE_APP_SANDBOX = NO; ENABLE_HARDENED_RUNTIME = YES; SWIFT_EMIT_LOC_STRINGS = YES;'
        settings += ' SWIFT_OPTIMIZATION_LEVEL = ' + ('"-Onone"; ENABLE_TESTABILITY = YES;' if name == 'Debug' else '"-O";')
        refs.append(add(kind+name, f'isa = XCBuildConfiguration; buildSettings = {{ {settings} }}; name = {name};'))
    configs[kind] = add(kind+'configs', f'isa = XCConfigurationList; buildConfigurations = ({",".join(refs)},); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
target = add('target', f'isa = PBXNativeTarget; buildConfigurationList = {configs["target"]}; buildPhases = ({",".join(phases)},); buildRules = (); dependencies = (); name = Compressor; packageProductDependencies = ({dep},); productName = Compressor; productReference = {product}; productType = "com.apple.product-type.application";')
project = add('project', f'isa = PBXProject; attributes = {{ LastUpgradeCheck = 2700; }}; buildConfigurationList = {configs["project"]}; compatibilityVersion = "Xcode 16.0"; developmentRegion = zh_CN; knownRegions = (en, zh_CN, Base,); mainGroup = {main}; packageReferences = ({pkg},); productRefGroup = {products}; projectDirPath = ""; projectRoot = ""; targets = ({target},);')
(root/'Compressor.xcodeproj/project.pbxproj').write_text('// !$*UTF8*$!\n{ archiveVersion = 1; classes = {}; objectVersion = 77; objects = {\n'+'\n'.join(objects)+f'\n}}; rootObject = {project}; }}\n')
(root/'Compressor.xcodeproj/xcshareddata/xcschemes/Compressor.xcscheme').write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2700" version="1.3">
<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" BuildableName="Compressor.app" BlueprintName="Compressor" ReferencedContainer="container:Compressor.xcodeproj"/></BuildActionEntry></BuildActionEntries></BuildAction>
<LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" BuildableName="Compressor.app" BlueprintName="Compressor" ReferencedContainer="container:Compressor.xcodeproj"/></BuildableProductRunnable></LaunchAction>
<ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"/>
<AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>''')
