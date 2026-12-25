#!/usr/bin/env python3
"""Generates DroidDeckTV.xcodeproj cleanly with deterministic IDs."""

from pathlib import Path
import hashlib

ROOT = Path(__file__).resolve().parent.parent
PROJ_DIR = ROOT / "DroidDeckTV.xcodeproj"


def oid(key: str) -> str:
    return hashlib.sha1(key.encode("utf-8")).hexdigest()[:24].upper()


def main() -> None:
    PROJ_DIR.mkdir(parents=True, exist_ok=True)

    swift_app_files = sorted(
        [str(p.relative_to(ROOT)) for p in (ROOT / "Sources").rglob("*.swift")]
    )
    objc_app_files = sorted(
        [str(p.relative_to(ROOT)) for p in (ROOT / "Sources").rglob("*.mm")]
    )
    runtime_c_cpp = sorted(
        [str(p.relative_to(ROOT)) for p in (ROOT / "Runtime").rglob("*.c")]
        + [str(p.relative_to(ROOT)) for p in (ROOT / "Runtime").rglob("*.cpp")]
        + [str(p.relative_to(ROOT)) for p in (ROOT / "Runtime").rglob("*.mm")]
    )
    gl_files = ["Frameworks/DDOpenGLBackend/DDOpenGLBackend.mm"]
    vk_files = ["Frameworks/DDVulkanBackend/DDVulkanBackend.mm"]
    test_files = ["Tests/DroidDeckTVTests/RuntimeAndSteamTests.swift"]
    bcl_folder = "Vendor/Mono/bcl"

    all_files = (
        swift_app_files
        + objc_app_files
        + runtime_c_cpp
        + gl_files
        + vk_files
        + test_files
        + [
            "Config/Info.plist",
            "Config/DroidDeckTV.entitlements",
            "Config/Framework-Info.plist",
            "Config/Tests-Info.plist",
            "Sources/Bridge/DroidDeckTV-Bridging-Header.h",
        ]
    )

    file_refs = {rel: oid(f"fileref:{rel}") for rel in all_files}
    file_refs[bcl_folder] = oid(f"fileref:{bcl_folder}")

    products = {
        "DroidDeckTV.app": oid("product:DroidDeckTV.app"),
        "libDDRuntimeCore.a": oid("product:libDDRuntimeCore.a"),
        "DDOpenGLBackend.framework": oid("product:DDOpenGLBackend.framework"),
        "DDVulkanBackend.framework": oid("product:DDVulkanBackend.framework"),
        "DroidDeckTVTests.xctest": oid("product:DroidDeckTVTests.xctest"),
    }

    build_files = []

    def add_bf(target: str, rel_or_prod: str, is_product: bool = False, attrs: str = "") -> str:
        bid = oid(f"bf:{target}:{rel_or_prod}")
        ref = products[rel_or_prod] if is_product else file_refs[rel_or_prod]
        settings = f" settings = {{ATTRIBUTES = ({attrs}); }};" if attrs else ""
        build_files.append(f"\t\t{bid} = {{isa = PBXBuildFile; fileRef = {ref};{settings} }};")
        return bid

    rt_srcs = [add_bf("DDRuntimeCore", r) for r in runtime_c_cpp]
    gl_srcs = [add_bf("DDOpenGLBackend", r) for r in gl_files]
    vk_srcs = [add_bf("DDVulkanBackend", r) for r in vk_files]
    app_srcs = [add_bf("DroidDeckTV", r) for r in swift_app_files + objc_app_files]
    test_srcs = [add_bf("DroidDeckTVTests", r) for r in test_files]

    app_link_rt = add_bf("DroidDeckTV:link", "libDDRuntimeCore.a", is_product=True)
    embed_gl = add_bf("DroidDeckTV:embed", "DDOpenGLBackend.framework", is_product=True, attrs="CodeSignOnCopy, RemoveHeadersOnCopy")
    embed_vk = add_bf("DroidDeckTV:embed", "DDVulkanBackend.framework", is_product=True, attrs="CodeSignOnCopy, RemoveHeadersOnCopy")
    copy_bcl = add_bf("DroidDeckTV:bcl", bcl_folder)
    test_link_rt = add_bf("DroidDeckTVTests:link", "libDDRuntimeCore.a", is_product=True)

    lines = [
        "// !$*UTF8*$!",
        "{",
        "\tarchiveVersion = 1;",
        "\tclasses = {};",
        "\tobjectVersion = 56;",
        "\tobjects = {",
        "/* Begin PBXBuildFile section */",
        *build_files,
        "/* End PBXBuildFile section */",
    ]

    proxies = []
    deps = []

    def add_dep(host: str, target_name: str, target_id: str) -> str:
        proxy_id = oid(f"proxy:{host}:{target_name}")
        dep_id = oid(f"dep:{host}:{target_name}")
        proxies.append(
            f"\t\t{proxy_id} = {{isa = PBXContainerItemProxy; containerPortal = {oid('project')}; "
            f"proxyType = 1; remoteGlobalIDString = {target_id}; remoteInfo = {target_name}; }};"
        )
        deps.append(
            f"\t\t{dep_id} = {{isa = PBXTargetDependency; target = {target_id}; targetProxy = {proxy_id}; }};"
        )
        return dep_id

    t_rt = oid("target:DDRuntimeCore")
    t_gl = oid("target:DDOpenGLBackend")
    t_vk = oid("target:DDVulkanBackend")
    t_app = oid("target:DroidDeckTV")
    t_test = oid("target:DroidDeckTVTests")

    app_deps = [
        add_dep("DroidDeckTV", "DDRuntimeCore", t_rt),
        add_dep("DroidDeckTV", "DDOpenGLBackend", t_gl),
        add_dep("DroidDeckTV", "DDVulkanBackend", t_vk),
    ]
    test_deps = [
        add_dep("DroidDeckTVTests", "DroidDeckTV", t_app),
    ]

    lines.append("/* Begin PBXContainerItemProxy section */")
    lines.extend(proxies)
    lines.append("/* End PBXContainerItemProxy section */")

    embed_phase_id = oid("phase:DroidDeckTV:embedFrameworks")
    bcl_phase_id = oid("phase:DroidDeckTV:copyBCL")
    lines.append("/* Begin PBXCopyFilesBuildPhase section */")
    lines.append(
        f"\t\t{embed_phase_id} = {{isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; "
        f"dstPath = \"\"; dstSubfolderSpec = 10; files = ({embed_gl}, {embed_vk}); name = \"Embed Frameworks\"; runOnlyForDeploymentPostprocessing = 0; }};"
    )
    lines.append(
        f"\t\t{bcl_phase_id} = {{isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; "
        f"dstPath = \"MonoBCL\"; dstSubfolderSpec = 7; files = ({copy_bcl}); name = \"Copy Mono BCL\"; runOnlyForDeploymentPostprocessing = 0; }};"
    )
    lines.append("/* End PBXCopyFilesBuildPhase section */")

    lines.append("/* Begin PBXFileReference section */")
    for rel, fid in file_refs.items():
        if rel == bcl_folder:
            lines.append(
                f"\t\t{fid} = {{isa = PBXFileReference; lastKnownFileType = folder; path = \"{rel}\"; sourceTree = \"<group>\"; }};"
            )
            continue
        ext = Path(rel).suffix
        ftype = {
            ".swift": "sourcecode.swift",
            ".c": "sourcecode.c.c",
            ".cpp": "sourcecode.cpp.cpp",
            ".mm": "sourcecode.cpp.objcpp",
            ".h": "sourcecode.c.h",
            ".plist": "text.plist.xml",
            ".entitlements": "text.plist.entitlements",
        }.get(ext, "text")
        lines.append(
            f"\t\t{fid} = {{isa = PBXFileReference; lastKnownFileType = {ftype}; path = \"{rel}\"; sourceTree = \"<group>\"; }};"
        )
    lines.append(f"\t\t{products['DroidDeckTV.app']} = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = DroidDeckTV.app; sourceTree = BUILT_PRODUCTS_DIR; }};")
    lines.append(f"\t\t{products['libDDRuntimeCore.a']} = {{isa = PBXFileReference; explicitFileType = archive.ar; includeInIndex = 0; path = libDDRuntimeCore.a; sourceTree = BUILT_PRODUCTS_DIR; }};")
    lines.append(f"\t\t{products['DDOpenGLBackend.framework']} = {{isa = PBXFileReference; explicitFileType = wrapper.framework; includeInIndex = 0; path = DDOpenGLBackend.framework; sourceTree = BUILT_PRODUCTS_DIR; }};")
    lines.append(f"\t\t{products['DDVulkanBackend.framework']} = {{isa = PBXFileReference; explicitFileType = wrapper.framework; includeInIndex = 0; path = DDVulkanBackend.framework; sourceTree = BUILT_PRODUCTS_DIR; }};")
    lines.append(f"\t\t{products['DroidDeckTVTests.xctest']} = {{isa = PBXFileReference; explicitFileType = wrapper.cfbundle; includeInIndex = 0; path = DroidDeckTVTests.xctest; sourceTree = BUILT_PRODUCTS_DIR; }};")
    lines.append("/* End PBXFileReference section */")

    fw_app = oid("phase:fw:app")
    fw_test = oid("phase:fw:test")
    fw_gl = oid("phase:fw:gl")
    fw_vk = oid("phase:fw:vk")
    lines.append("/* Begin PBXFrameworksBuildPhase section */")
    lines.append(f"\t\t{fw_app} = {{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = ({app_link_rt}); runOnlyForDeploymentPostprocessing = 0; }};")
    lines.append(f"\t\t{fw_test} = {{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = ({test_link_rt}); runOnlyForDeploymentPostprocessing = 0; }};")
    lines.append(f"\t\t{fw_gl} = {{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; }};")
    lines.append(f"\t\t{fw_vk} = {{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; }};")
    lines.append("/* End PBXFrameworksBuildPhase section */")

    g_root = oid("group:root")
    g_products = oid("group:products")
    src_refs = ", ".join(file_refs[r] for r in list(all_files) + [bcl_folder])
    prod_refs = ", ".join(products.values())
    lines.append("/* Begin PBXGroup section */")
    lines.append(f"\t\t{g_root} = {{isa = PBXGroup; children = ({src_refs}, {g_products}); sourceTree = \"<group>\"; }};")
    lines.append(f"\t\t{g_products} = {{isa = PBXGroup; children = ({prod_refs}); name = Products; sourceTree = \"<group>\"; }};")
    lines.append("/* End PBXGroup section */")

    s_rt = oid("phase:src:rt")
    s_gl = oid("phase:src:gl")
    s_vk = oid("phase:src:vk")
    s_app = oid("phase:src:app")
    s_test = oid("phase:src:test")
    lines.append("/* Begin PBXSourcesBuildPhase section */")
    lines.append(f"\t\t{s_rt} = {{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({', '.join(rt_srcs)}); runOnlyForDeploymentPostprocessing = 0; }};")
    lines.append(f"\t\t{s_gl} = {{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({', '.join(gl_srcs)}); runOnlyForDeploymentPostprocessing = 0; }};")
    lines.append(f"\t\t{s_vk} = {{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({', '.join(vk_srcs)}); runOnlyForDeploymentPostprocessing = 0; }};")
    lines.append(f"\t\t{s_app} = {{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({', '.join(app_srcs)}); runOnlyForDeploymentPostprocessing = 0; }};")
    lines.append(f"\t\t{s_test} = {{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({', '.join(test_srcs)}); runOnlyForDeploymentPostprocessing = 0; }};")
    lines.append("/* End PBXSourcesBuildPhase section */")

    cl_proj = oid("cfglist:project")
    cl_rt = oid("cfglist:rt")
    cl_gl = oid("cfglist:gl")
    cl_vk = oid("cfglist:vk")
    cl_app = oid("cfglist:app")
    cl_test = oid("cfglist:test")

    lines.append("/* Begin PBXNativeTarget section */")
    lines.append(f"\t\t{t_rt} = {{isa = PBXNativeTarget; buildConfigurationList = {cl_rt}; buildPhases = ({s_rt}); buildRules = (); dependencies = (); name = DDRuntimeCore; productName = DDRuntimeCore; productReference = {products['libDDRuntimeCore.a']}; productType = \"com.apple.product-type.library.static\"; }};")
    lines.append(f"\t\t{t_gl} = {{isa = PBXNativeTarget; buildConfigurationList = {cl_gl}; buildPhases = ({s_gl}, {fw_gl}); buildRules = (); dependencies = (); name = DDOpenGLBackend; productName = DDOpenGLBackend; productReference = {products['DDOpenGLBackend.framework']}; productType = \"com.apple.product-type.framework\"; }};")
    lines.append(f"\t\t{t_vk} = {{isa = PBXNativeTarget; buildConfigurationList = {cl_vk}; buildPhases = ({s_vk}, {fw_vk}); buildRules = (); dependencies = (); name = DDVulkanBackend; productName = DDVulkanBackend; productReference = {products['DDVulkanBackend.framework']}; productType = \"com.apple.product-type.framework\"; }};")
    lines.append(f"\t\t{t_app} = {{isa = PBXNativeTarget; buildConfigurationList = {cl_app}; buildPhases = ({s_app}, {fw_app}, {embed_phase_id}, {bcl_phase_id}); buildRules = (); dependencies = ({', '.join(app_deps)}); name = DroidDeckTV; productName = DroidDeckTV; productReference = {products['DroidDeckTV.app']}; productType = \"com.apple.product-type.application\"; }};")
    lines.append(f"\t\t{t_test} = {{isa = PBXNativeTarget; buildConfigurationList = {cl_test}; buildPhases = ({s_test}, {fw_test}); buildRules = (); dependencies = ({', '.join(test_deps)}); name = DroidDeckTVTests; productName = DroidDeckTVTests; productReference = {products['DroidDeckTVTests.xctest']}; productType = \"com.apple.product-type.bundle.unit-test\"; }};")
    lines.append("/* End PBXNativeTarget section */")

    target_attrs = (
        f"{t_app} = {{DevelopmentTeam = K8LZ9X4DR7; ProvisioningStyle = Automatic; }}; "
        f"{t_gl} = {{DevelopmentTeam = K8LZ9X4DR7; ProvisioningStyle = Automatic; }}; "
        f"{t_vk} = {{DevelopmentTeam = K8LZ9X4DR7; ProvisioningStyle = Automatic; }}; "
        f"{t_test} = {{DevelopmentTeam = K8LZ9X4DR7; ProvisioningStyle = Automatic; TestTargetID = {t_app}; }};"
    )
    lines.append("/* Begin PBXProject section */")
    lines.append(
        f"\t\t{oid('project')} = {{isa = PBXProject; attributes = {{BuildIndependentTargetsInParallel = 1; LastSwiftUpdateCheck = 2700; LastUpgradeCheck = 2700; TargetAttributes = {{{target_attrs}}}; }}; "
        f"buildConfigurationList = {cl_proj}; compatibilityVersion = \"Xcode 14.0\"; developmentRegion = en; hasScannedForEncodings = 0; knownRegions = (en, Base); "
        f"mainGroup = {g_root}; productRefGroup = {g_products}; projectDirPath = \"\"; projectRoot = \"\"; "
        f"targets = ({t_app}, {t_rt}, {t_gl}, {t_vk}, {t_test}); }};"
    )
    lines.append("/* End PBXProject section */")

    lines.append("/* Begin PBXTargetDependency section */")
    lines.extend(deps)
    lines.append("/* End PBXTargetDependency section */")

    cfg_blocks = []
    cfg_lists = []

    def add_cfg_pair(name: str, list_id: str, settings: dict) -> None:
        ids = []
        for cfg_name in ("Debug", "Release"):
            cid = oid(f"cfg:{name}:{cfg_name}")
            ids.append(cid)
            s = dict(settings)
            if name == "project":
                if cfg_name == "Debug":
                    s["GCC_OPTIMIZATION_LEVEL"] = "0"
                    s["SWIFT_OPTIMIZATION_LEVEL"] = "-Onone"
                    s["ONLY_ACTIVE_ARCH"] = "YES"
                    s["ENABLE_TESTABILITY"] = "YES"
                else:
                    s["SWIFT_OPTIMIZATION_LEVEL"] = "-O"
            kv = " ".join(f"{k} = {v};" for k, v in s.items())
            cfg_blocks.append(f"\t\t{cid} = {{isa = XCBuildConfiguration; buildSettings = {{{kv}}}; name = {cfg_name}; }};")
        cfg_lists.append(
            f"\t\t{list_id} = {{isa = XCConfigurationList; buildConfigurations = ({', '.join(ids)}); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release; }};"
        )

    header_paths = (
        "(\"$(SRCROOT)/Runtime/DDFEXInterpreter/include\", "
        "\"$(SRCROOT)/Runtime/DDWineDarwin/include\", "
        "\"$(SRCROOT)/Runtime/DDGraphicsLoader/include\", "
        "\"$(SRCROOT)/Runtime/DDMonoHost/include\", "
        "\"$(SRCROOT)/Sources/Bridge\", "
        "\"$(SRCROOT)/Vendor/include\", "
        "\"$(SRCROOT)/Vendor/Mono/tvos/include/mono-2.0\")"
    )

    add_cfg_pair("project", cl_proj, {
        "SDKROOT": "appletvos",
        "SUPPORTED_PLATFORMS": "\"appletvos appletvsimulator\"",
        "\"ARCHS[sdk=appletvsimulator*]\"": "arm64",
        "TVOS_DEPLOYMENT_TARGET": "17.0",
        "SWIFT_VERSION": "5.0",
        "CLANG_CXX_LANGUAGE_STANDARD": "\"gnu++20\"",
        "CODE_SIGN_STYLE": "Automatic",
        "DEVELOPMENT_TEAM": "K8LZ9X4DR7",
        "\"CODE_SIGN_IDENTITY[sdk=appletvos*]\"": "\"Apple Development\"",
        "DEAD_CODE_STRIPPING": "YES",
        "HEADER_SEARCH_PATHS": header_paths,
    })
    add_cfg_pair("rt", cl_rt, {
        "PRODUCT_NAME": "\"$(TARGET_NAME)\"",
        "SKIP_INSTALL": "YES",
    })

    fw_base = {
        "DEFINES_MODULE": "YES",
        "INFOPLIST_FILE": "\"Config/Framework-Info.plist\"",
        "GENERATE_INFOPLIST_FILE": "NO",
        "LD_RUNPATH_SEARCH_PATHS": "\"$(inherited) @executable_path/Frameworks @loader_path/Frameworks\"",
        "CLANG_ENABLE_OBJC_ARC": "YES",
        "SKIP_INSTALL": "YES",
    }
    add_cfg_pair("gl", cl_gl, {
        **fw_base,
        "PRODUCT_BUNDLE_IDENTIFIER": "com.droiddeck.appletv.openglbackend",
        "PRODUCT_NAME": "DDOpenGLBackend",
        "\"LIBRARY_SEARCH_PATHS[sdk=appletvos*]\"": "\"$(SRCROOT)/Vendor/tvos/lib\"",
        "\"LIBRARY_SEARCH_PATHS[sdk=appletvsimulator*]\"": "\"$(SRCROOT)/Vendor/tvossim/lib\"",
        "OTHER_LDFLAGS": "\"-lc++ -lGL -lMetalANGLE_static_tvos -framework Foundation -framework Metal -framework QuartzCore -framework CoreGraphics -framework UIKit -framework IOSurface -framework OpenGLES\"",
    })
    add_cfg_pair("vk", cl_vk, {
        **fw_base,
        "PRODUCT_BUNDLE_IDENTIFIER": "com.droiddeck.appletv.vulkanbackend",
        "PRODUCT_NAME": "DDVulkanBackend",
        "\"LIBRARY_SEARCH_PATHS[sdk=appletvos*]\"": "\"$(SRCROOT)/Vendor/MoltenVK/tvos\"",
        "\"LIBRARY_SEARCH_PATHS[sdk=appletvsimulator*]\"": "\"$(SRCROOT)/Vendor/MoltenVK/tvossim\"",
        "OTHER_LDFLAGS": "\"-lc++ -lMoltenVK -framework Foundation -framework Metal -framework QuartzCore -framework CoreGraphics -framework UIKit -framework IOSurface\"",
    })

    app_ldflags_tvos = (
        "\"-lc++ -liconv -lz -lzstd -llzma -Wl,-export_dynamic "
        "-Wl,-force_load,$(SRCROOT)/Vendor/tvos/lib/libSDL3.a "
        "-Wl,-force_load,$(SRCROOT)/Vendor/tvos/lib/libFNA3D.a "
        "-Wl,-force_load,$(SRCROOT)/Vendor/tvos/lib/libFAudio.a "
        "-lmojoshader "
        "$(SRCROOT)/Vendor/Mono/tvos/libmonosgen-2.0.a "
        "$(SRCROOT)/Vendor/Mono/tvos/libSystem.Private.CoreLib.dll.a "
        "-Wl,-force_load,$(SRCROOT)/Vendor/Mono/tvos/libSystem.Native.a "
        "-Wl,-force_load,$(SRCROOT)/Vendor/Mono/tvos/libSystem.IO.Compression.Native.a "
        "-Wl,-force_load,$(SRCROOT)/Vendor/Mono/tvos/libSystem.Globalization.Native.a "
        "-Wl,-force_load,$(SRCROOT)/Vendor/Mono/tvos/libSystem.Security.Cryptography.Native.Apple.a "
        "-Wl,-force_load,$(SRCROOT)/Vendor/Mono/tvos/libbrotlicommon.a "
        "-Wl,-force_load,$(SRCROOT)/Vendor/Mono/tvos/libbrotlidec.a "
        "-Wl,-force_load,$(SRCROOT)/Vendor/Mono/tvos/libbrotlienc.a "
        "-licucore "
        "-lmono-component-marshal-ilgen-static -lmono-component-hot_reload-stub-static "
        "-lmono-component-diagnostics_tracing-stub-static -lmono-component-debugger-stub-static "
        "-framework AudioToolbox -framework AVFoundation -framework CoreAudio -framework CoreBluetooth -framework CoreGraphics "
        "-framework CoreHaptics -framework CoreImage -framework GameController -framework Metal "
        "-framework Network -framework QuartzCore -framework Security -framework UIKit -framework UserNotifications\""
    )
    app_ldflags_sim = app_ldflags_tvos.replace("/Vendor/tvos/lib/", "/Vendor/tvossim/lib/").replace("/Vendor/Mono/tvos/", "/Vendor/Mono/tvossim/")

    add_cfg_pair("app", cl_app, {
        "ASSETCATALOG_COMPILER_APPICON_NAME": "\"\"",
        "CODE_SIGN_ENTITLEMENTS": "\"Config/DroidDeckTV.entitlements\"",
        "DEAD_CODE_STRIPPING": "NO",
        "INFOPLIST_FILE": "\"Config/Info.plist\"",
        "LD_RUNPATH_SEARCH_PATHS": "\"$(inherited) @executable_path/Frameworks\"",
        "\"LIBRARY_SEARCH_PATHS[sdk=appletvos*]\"": "\"$(SRCROOT)/Vendor/tvos/lib $(SRCROOT)/Vendor/Mono/tvos\"",
        "\"LIBRARY_SEARCH_PATHS[sdk=appletvsimulator*]\"": "\"$(SRCROOT)/Vendor/tvossim/lib $(SRCROOT)/Vendor/Mono/tvossim\"",
        "\"OTHER_LDFLAGS[sdk=appletvos*]\"": app_ldflags_tvos,
        "\"OTHER_LDFLAGS[sdk=appletvsimulator*]\"": app_ldflags_sim,
        "PRODUCT_BUNDLE_IDENTIFIER": "com.droiddeck.appletv",
        "PRODUCT_NAME": "\"$(TARGET_NAME)\"",
        "SWIFT_OBJC_BRIDGING_HEADER": "\"Sources/Bridge/DroidDeckTV-Bridging-Header.h\"",
        "CLANG_ENABLE_OBJC_ARC": "YES",
    })
    add_cfg_pair("test", cl_test, {
        "BUNDLE_LOADER": "\"$(TEST_HOST)\"",
        "INFOPLIST_FILE": "\"Config/Tests-Info.plist\"",
        "LD_RUNPATH_SEARCH_PATHS": "\"$(inherited) @executable_path/Frameworks @loader_path/Frameworks\"",
        "PRODUCT_BUNDLE_IDENTIFIER": "com.droiddeck.appletv.tests",
        "PRODUCT_NAME": "\"$(TARGET_NAME)\"",
        "TEST_HOST": "\"$(BUILT_PRODUCTS_DIR)/DroidDeckTV.app/DroidDeckTV\"",
        "OTHER_LDFLAGS": "\"-lc++\"",
    })

    lines.append("/* Begin XCBuildConfiguration section */")
    lines.extend(cfg_blocks)
    lines.append("/* End XCBuildConfiguration section */")
    lines.append("/* Begin XCConfigurationList section */")
    lines.extend(cfg_lists)
    lines.append("/* End XCConfigurationList section */")
    lines.append("\t};")
    lines.append(f"\trootObject = {oid('project')};")
    lines.append("}")

    (PROJ_DIR / "project.pbxproj").write_text("\n".join(lines) + "\n", encoding="utf-8")

    scheme_dir = PROJ_DIR / "xcshareddata/xcschemes"
    scheme_dir.mkdir(parents=True, exist_ok=True)
    scheme_xml = f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2700" version="1.7">
   <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{t_app}" BuildableName="DroidDeckTV.app" BlueprintName="DroidDeckTV" ReferencedContainer="container:DroidDeckTV.xcodeproj"/>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES">
      <Testables>
         <TestableReference skipped="NO">
            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{t_test}" BuildableName="DroidDeckTVTests.xctest" BlueprintName="DroidDeckTVTests" ReferencedContainer="container:DroidDeckTV.xcodeproj"/>
         </TestableReference>
      </Testables>
   </TestAction>
   <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" allowLocationSimulation="YES">
      <BuildableProductRunnable runnableDebuggingMode="0">
         <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{t_app}" BuildableName="DroidDeckTV.app" BlueprintName="DroidDeckTV" ReferencedContainer="container:DroidDeckTV.xcodeproj"/>
      </BuildableProductRunnable>
   </LaunchAction>
</Scheme>
"""
    (scheme_dir / "DroidDeckTV.xcscheme").write_text(scheme_xml, encoding="utf-8")
    print(f"Generated {PROJ_DIR}")


if __name__ == "__main__":
    main()
