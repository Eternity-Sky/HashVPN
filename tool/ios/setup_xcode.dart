// Wires the PacketTunnel app-extension target, Libbox.xcframework and the
// Rust libhashvpn_ffi.dylib into apps/flutter/ios/Runner.xcodeproj.
//
//   dart run tool/ios/setup_xcode.dart
//
// Run from the repo root. Idempotent: safe to re-run; the resulting
// project.pbxproj is committed, so CI does not need to run this.
import 'dart:io';

import 'pbxproj.dart';

const _iosDir = 'apps/flutter/ios';
const _projectPath = '$_iosDir/Runner.xcodeproj';
const _targetName = 'PacketTunnel';
const _bundleId = 'dev.hashvpn.hashvpn.PacketTunnel';
const _appGroup = 'group.dev.hashvpn.hashvpn';
const _deploymentTarget = '15.0';

void main() {
  final pbxFile = File('$_projectPath/project.pbxproj');
  final pbx = PbxProject(pbxFile.readAsStringSync());
  final all = pbx.objects;

  final runnerId = pbx.targetId('Runner');
  if (runnerId == null) throw StateError('No Runner target');

  final runner = all[runnerId]!;
  final runnerConfigListId = runner['buildConfigurationList']! as String;
  final runnerConfigIds = pbx.configurationIds(runnerConfigListId);
  final runnerConfigs = pbx.configurations(runnerConfigListId);
  final runnerSettings = runnerConfigs.values.first;
  final team = runnerSettings['DEVELOPMENT_TEAM'] as String?;

  final projectConfigNames = pbx
      .configurations(pbx.project['buildConfigurationList']! as String)
      .keys
      .toList();

  // Reuse Runner's xcconfig references (Debug.xcconfig etc.) so
  // FLUTTER_BUILD_NAME / Generated.xcconfig resolve for the extension.
  final baseRefs = <String, String?>{
    for (final entry in runnerConfigIds.entries)
      entry.key: all[entry.value]?['baseConfigurationReference'] as String?,
  };

  // --- PacketTunnel extension target ------------------------------------
  var targetId = pbx.targetId(_targetName);
  if (targetId == null) {
    targetId = _addExtensionTarget(
      pbx,
      runnerId: runnerId,
      configNames: projectConfigNames,
      baseRefs: baseRefs,
      team: team,
    );
    stdout.writeln('added target $_targetName');
  } else {
    stdout.writeln('target $_targetName already exists');
  }

  // --- Runner entitlements ------------------------------------------------
  for (final entry in runnerConfigIds.entries) {
    final configId = entry.value;
    final path = all[configId]?['CODE_SIGN_ENTITLEMENTS'] as String?;
    pbx.setBuildSetting(
      configId,
      'CODE_SIGN_ENTITLEMENTS',
      path ?? 'Runner/Runner.entitlements',
    );
  }
  _ensureFileInGroup(pbx, groupPath: 'Runner', filePath: 'Runner.entitlements');

  // --- Libbox.xcframework -------------------------------------------------
  final fwId = _ensureFileRef(
    pbx,
    path: 'Frameworks/Libbox.xcframework',
    name: 'Libbox.xcframework',
    type: 'wrapper.xcframework',
  );
  _ensureBuildFile(
    pbx,
    objectId: targetId,
    phaseIsa: 'PBXFrameworksBuildPhase',
    fileRefId: fwId,
    comment: 'Libbox.xcframework in Frameworks',
    key: 'Libbox.xcframework',
  );
  _ensureBuildFile(
    pbx,
    objectId: runnerId,
    phaseIsa: 'PBXFrameworksBuildPhase',
    fileRefId: fwId,
    comment: 'Libbox.xcframework in Frameworks',
    key: 'Libbox.xcframework',
  );
  _ensureBuildFile(
    pbx,
    objectId: runnerId,
    phaseIsa: 'PBXCopyFilesBuildPhase',
    phaseName: 'Embed Frameworks',
    fileRefId: fwId,
    comment: 'Libbox.xcframework in Embed Frameworks',
    key: 'Libbox.xcframework',
    embed: true,
  );

  // --- Rust FFI dylib → Runner bundle --------------------------------------
  final dylibId = _ensureFileRef(
    pbx,
    path: 'libhashvpn_ffi.dylib',
    name: 'libhashvpn_ffi.dylib',
    type: 'compiled.mach-o.dylib',
    groupPath: 'Runner',
  );
  _ensureBuildFile(
    pbx,
    objectId: runnerId,
    phaseIsa: 'PBXResourcesBuildPhase',
    fileRefId: dylibId,
    comment: 'libhashvpn_ffi.dylib in Resources',
    key: 'libhashvpn_ffi.dylib',
  );

  // --- VpnPlugin.swift → Runner Sources ------------------------------------
  final vpnPluginId = _ensureFileRef(
    pbx,
    path: 'VpnPlugin.swift',
    name: 'VpnPlugin.swift',
    type: 'sourcecode.swift',
    groupPath: 'Runner',
  );
  _ensureBuildFile(
    pbx,
    objectId: runnerId,
    phaseIsa: 'PBXSourcesBuildPhase',
    fileRefId: vpnPluginId,
    comment: 'VpnPlugin.swift in Sources',
    key: 'VpnPlugin.swift',
  );

  // --- libresolv for libbox's res_* symbols --------------------------------
  // Both Runner (CommandClient) and PacketTunnel link Libbox.xcframework,
  // whose Go code calls res_ninit/res_nclose/res_nsearch.
  final extConfigListId =
      pbx.objects[targetId]!['buildConfigurationList']! as String;
  final allConfigIds = [
    ...runnerConfigIds.values,
    ...pbx.configurationIds(extConfigListId).values,
  ];
  for (final configId in allConfigIds) {
    pbx.setBuildSettingRaw(
      configId,
      'OTHER_LDFLAGS',
      '("\$(inherited)", "-lresolv")',
    );
  }

  // --- UIKit: libbox references UIDevice (device model in reports) ----------
  // The PacketTunnel extension does not link UIKit implicitly, so add the
  // system framework to both targets' Frameworks phases.
  _ensureSystemFramework(
    pbx,
    name: 'UIKit.framework',
    targetIds: [runnerId, targetId],
  );

  pbxFile.writeAsStringSync(pbx.text);
  stdout.writeln('updated ${pbxFile.path}');
}

// ---------------------------------------------------------------------------

String _addExtensionTarget(
  PbxProject pbx, {
  required String runnerId,
  required List<String> configNames,
  required Map<String, String?> baseRefs,
  required String? team,
}) {
  final q = PbxProject.quote;
  final ids = {
    for (final key in [
      'target',
      'product',
      'group',
      'provider',
      'platform',
      'info',
      'entitlements',
      'providerBuild',
      'platformBuild',
      'sources',
      'frameworks',
      'resources',
      'configList',
      'proxy',
      'dependency',
      'embed',
      'embedBuild',
      'fwBuild',
    ])
      key: pbx.newId(),
  };
  final configIds = {for (final c in configNames) c: pbx.newId()};

  Map<String, String> settings(String config) => {
    'APPLICATION_EXTENSION_API_ONLY': 'YES',
    'CODE_SIGN_ENTITLEMENTS': '$_targetName/$_targetName.entitlements',
    'CODE_SIGN_STYLE': 'Automatic',
    if (team != null) 'DEVELOPMENT_TEAM': team,
    'ENABLE_BITCODE': 'NO',
    'GENERATE_INFOPLIST_FILE': 'NO',
    'INFOPLIST_FILE': '$_targetName/Info.plist',
    'IPHONEOS_DEPLOYMENT_TARGET': _deploymentTarget,
    'PRODUCT_BUNDLE_IDENTIFIER': _bundleId,
    'PRODUCT_BUNDLE_PACKAGE_TYPE': 'XPC!',
    'PRODUCT_NAME': r'$(TARGET_NAME)',
    'SDKROOT': 'iphoneos',
    'SKIP_INSTALL': 'YES',
    'SWIFT_VERSION': '5.0',
    'TARGETED_DEVICE_FAMILY': '1,2',
    if (config != 'Debug') 'VALIDATE_PRODUCT': 'YES',
  };

  pbx.addObjects(
    'PBXFileReference',
    '\t\t${ids['product']} /* $_targetName.appex */ = {isa = PBXFileReference; explicitFileType = "wrapper.app-extension"; includeInIndex = 0; path = $_targetName.appex; sourceTree = BUILT_PRODUCTS_DIR; };\n'
    '\t\t${ids['provider']} /* PacketTunnelProvider.swift */ = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = PacketTunnelProvider.swift; sourceTree = "<group>"; };\n'
    '\t\t${ids['platform']} /* PlatformInterface.swift */ = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = PlatformInterface.swift; sourceTree = "<group>"; };\n'
    '\t\t${ids['info']} /* Info.plist */ = {isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = "<group>"; };\n'
    '\t\t${ids['entitlements']} /* $_targetName.entitlements */ = {isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = $_targetName.entitlements; sourceTree = "<group>"; };\n',
  );

  pbx.addObjects(
    'PBXBuildFile',
    '\t\t${ids['providerBuild']} /* PacketTunnelProvider.swift in Sources */ = {isa = PBXBuildFile; fileRef = ${ids['provider']} /* PacketTunnelProvider.swift */; };\n'
    '\t\t${ids['platformBuild']} /* PlatformInterface.swift in Sources */ = {isa = PBXBuildFile; fileRef = ${ids['platform']} /* PlatformInterface.swift */; };\n'
    '\t\t${ids['embedBuild']} /* $_targetName.appex in Embed Foundation Extensions */ = {isa = PBXBuildFile; fileRef = ${ids['product']} /* $_targetName.appex */; settings = {ATTRIBUTES = (RemoveHeadersOnCopy, ); }; };\n',
  );

  pbx.addObjects(
    'PBXGroup',
    '\t\t${ids['group']} /* $_targetName */ = {\n'
    '\t\t\tisa = PBXGroup;\n'
    '\t\t\tchildren = (\n'
    '\t\t\t\t${ids['provider']} /* PacketTunnelProvider.swift */,\n'
    '\t\t\t\t${ids['platform']} /* PlatformInterface.swift */,\n'
    '\t\t\t\t${ids['info']} /* Info.plist */,\n'
    '\t\t\t\t${ids['entitlements']} /* $_targetName.entitlements */,\n'
    '\t\t\t);\n'
    '\t\t\tpath = $_targetName;\n'
    '\t\t\tsourceTree = "<group>";\n'
    '\t\t};\n',
  );

  String phase(String isa, String id, String title, List<String> files) =>
      '\t\t$id /* $title */ = {\n'
      '\t\t\tisa = $isa;\n'
      '\t\t\tbuildActionMask = 2147483647;\n'
      '\t\t\tfiles = (\n'
      '${[for (final f in files) '\t\t\t\t$f,\n'].join()}\t\t\t);\n'
      '\t\t\trunOnlyForDeploymentPostprocessing = 0;\n'
      '\t\t};\n';

  pbx.addObjects(
    'PBXSourcesBuildPhase',
    phase('PBXSourcesBuildPhase', ids['sources']!, 'Sources', [
      '${ids['providerBuild']} /* PacketTunnelProvider.swift in Sources */',
      '${ids['platformBuild']} /* PlatformInterface.swift in Sources */',
    ]),
  );
  pbx.addObjects(
    'PBXFrameworksBuildPhase',
    phase('PBXFrameworksBuildPhase', ids['frameworks']!, 'Frameworks', [
      // Libbox.xcframework build file is appended later via _ensureBuildFile.
    ]),
  );
  pbx.addObjects(
    'PBXResourcesBuildPhase',
    phase('PBXResourcesBuildPhase', ids['resources']!, 'Resources', const []),
  );

  // XCBuildConfiguration per config name.
  final configObjects = StringBuffer();
  for (final config in configNames) {
    final baseRef = baseRefs[config];
    configObjects.write(
      '\t\t${configIds[config]} /* $config */ = {\n'
      '\t\t\tisa = XCBuildConfiguration;\n'
      '${baseRef != null ? '\t\t\tbaseConfigurationReference = $baseRef /* ${config}xconfig */;\n' : ''}'
      '\t\t\tbuildSettings = {\n'
      '${[for (final e in settings(config).entries) '\t\t\t\t${e.key} = ${q(e.value)};\n'].join()}'
      '\t\t\t\tLD_RUNPATH_SEARCH_PATHS = (\n'
      '\t\t\t\t\t"\$(inherited)",\n'
      '\t\t\t\t\t"@executable_path/Frameworks",\n'
      '\t\t\t\t\t"@executable_path/../../Frameworks",\n'
      '\t\t\t\t);\n'
      '\t\t\t};\n'
      '\t\t\tname = $config;\n'
      '\t\t};\n',
    );
  }
  pbx.addObjects('XCBuildConfiguration', configObjects.toString());

  pbx.addObjects(
    'XCConfigurationList',
    '\t\t${ids['configList']} /* Build configuration list for PBXNativeTarget "$_targetName" */ = {\n'
    '\t\t\tisa = XCConfigurationList;\n'
    '\t\t\tbuildConfigurations = (\n'
    '${[for (final c in configNames) '\t\t\t\t${configIds[c]} /* $c */,\n'].join()}'
    '\t\t\t);\n'
    '\t\t\tdefaultConfigurationIsVisible = 0;\n'
    '\t\t\tdefaultConfigurationName = Release;\n'
    '\t\t};\n',
  );

  pbx.addObjects(
    'PBXNativeTarget',
    '\t\t${ids['target']} /* $_targetName */ = {\n'
    '\t\t\tisa = PBXNativeTarget;\n'
    '\t\t\tbuildConfigurationList = ${ids['configList']} /* Build configuration list for PBXNativeTarget "$_targetName" */;\n'
    '\t\t\tbuildPhases = (\n'
    '\t\t\t\t${ids['sources']} /* Sources */,\n'
    '\t\t\t\t${ids['frameworks']} /* Frameworks */,\n'
    '\t\t\t\t${ids['resources']} /* Resources */,\n'
    '\t\t\t);\n'
    '\t\t\tbuildRules = (\n'
    '\t\t\t);\n'
    '\t\t\tdependencies = (\n'
    '\t\t\t);\n'
    '\t\t\tname = $_targetName;\n'
    '\t\t\tproductName = $_targetName;\n'
    '\t\t\tproductReference = ${ids['product']} /* $_targetName.appex */;\n'
    '\t\t\tproductType = "com.apple.product-type.app-extension";\n'
    '\t\t};\n',
  );

  pbx.addObjects(
    'PBXContainerItemProxy',
    '\t\t${ids['proxy']} /* PBXContainerItemProxy */ = {\n'
    '\t\t\tisa = PBXContainerItemProxy;\n'
    '\t\t\tcontainerPortal = ${pbx.rootId} /* Project object */;\n'
    '\t\t\tproxyType = 1;\n'
    '\t\t\tremoteGlobalIDString = ${ids['target']};\n'
    '\t\t\tremoteInfo = $_targetName;\n'
    '\t\t};\n',
  );
  pbx.addObjects(
    'PBXTargetDependency',
    '\t\t${ids['dependency']} /* PBXTargetDependency */ = {\n'
    '\t\t\tisa = PBXTargetDependency;\n'
    '\t\t\ttarget = ${ids['target']} /* $_targetName */;\n'
    '\t\t\ttargetProxy = ${ids['proxy']} /* PBXContainerItemProxy */;\n'
    '\t\t};\n',
  );

  pbx.addObjects(
    'PBXCopyFilesBuildPhase',
    '\t\t${ids['embed']} /* Embed Foundation Extensions */ = {\n'
    '\t\t\tisa = PBXCopyFilesBuildPhase;\n'
    '\t\t\tbuildActionMask = 2147483647;\n'
    '\t\t\tdstPath = "";\n'
    '\t\t\tdstSubfolderSpec = 13;\n'
    '\t\t\tfiles = (\n'
    '\t\t\t\t${ids['embedBuild']} /* $_targetName.appex in Embed Foundation Extensions */,\n'
    '\t\t\t);\n'
    '\t\t\tname = "Embed Foundation Extensions";\n'
    '\t\t\trunOnlyForDeploymentPostprocessing = 0;\n'
    '\t\t};\n',
  );

  final all = pbx.objects;
  final project = pbx.project;
  pbx.addToList(pbx.rootId, 'targets', '${ids['target']} /* $_targetName */,');
  pbx.addToList(
    project['mainGroup']! as String,
    'children',
    '${ids['group']} /* $_targetName */,',
  );
  final products = project['productRefGroup'] as String?;
  if (products != null) {
    pbx.addToList(products, 'children', '${ids['product']} /* $_targetName.appex */,');
  }
  pbx.addToList(
    runnerId,
    'dependencies',
    '${ids['dependency']} /* PBXTargetDependency */,',
  );

  // The embed phase must run before Flutter's "Thin Binary" script phase,
  // otherwise Xcode reports a dependency cycle inside Runner.
  final phases = (all[runnerId]!['buildPhases']! as List).cast<String>();
  final thin = phases.indexWhere((id) => all[id]?['name'] == 'Thin Binary');
  pbx.addToList(
    runnerId,
    'buildPhases',
    '${ids['embed']} /* Embed Foundation Extensions */,',
    after: thin > 0 ? phases[thin - 1] : null,
  );

  // Link Libbox.xcframework into the extension's Frameworks phase.
  // (Done by caller via _ensureBuildFile on targetId.)
  return ids['target']!;
}

/// Finds or creates a PBXFileReference; returns its id. Idempotent by path.
String _ensureFileRef(
  PbxProject pbx, {
  required String path,
  required String name,
  required String type,
  String? groupPath,
}) {
  if (pbx.text.contains('path = $path;')) {
    // Locate existing ref id.
    final match = RegExp(
      '(\\w{24}) /\\* ${RegExp.escape(name)} \\*/ = \\{isa = PBXFileReference;[^}]*path = ${RegExp.escape(path)};',
    ).firstMatch(pbx.text);
    if (match != null) return match.group(1)!;
  }
  final id = pbx.newId();
  pbx.addObjects(
    'PBXFileReference',
    '\t\t$id /* $name */ = {isa = PBXFileReference; lastKnownFileType = "$type"; name = $name; path = $path; sourceTree = "<group>"; };\n',
  );
  // Attach to mainGroup (or the named subgroup) for visibility.
  final groupId = _groupId(pbx, groupPath);
  pbx.addToList(groupId, 'children', '$id /* $name */,');
  return id;
}

String _groupId(PbxProject pbx, String? path) {
  if (path == null) return pbx.project['mainGroup']! as String;
  final all = pbx.objects;
  final mainChildren =
      (all[pbx.project['mainGroup']! as String]!['children']! as List)
          .cast<String>();
  for (final id in mainChildren) {
    final g = all[id];
    if (g?['isa'] == 'PBXGroup' &&
        (g?['path'] == path || g?['name'] == path)) {
      return id;
    }
  }
  throw StateError('Group $path not found');
}

/// Finds or creates an SDKROOT system-framework PBXFileReference and links
/// it into each target's Frameworks phase.
void _ensureSystemFramework(
  PbxProject pbx, {
  required String name,
  required List<String> targetIds,
}) {
  var refId = RegExp(
    '(\\w{24}) /\\* ${RegExp.escape(name)} \\*/ = \\{isa = PBXFileReference;[^}]*path = System/Library/Frameworks/${RegExp.escape(name)};',
  ).firstMatch(pbx.text)?.group(1);
  if (refId == null) {
    refId = pbx.newId();
    pbx.addObjects(
      'PBXFileReference',
      '\t\t$refId /* $name */ = {isa = PBXFileReference; lastKnownFileType = wrapper.framework; name = $name; path = System/Library/Frameworks/$name; sourceTree = SDKROOT; };\n',
    );
    pbx.addToList(
      pbx.project['mainGroup']! as String,
      'children',
      '$refId /* $name */,',
    );
  }
  for (final targetId in targetIds) {
    _ensureBuildFile(
      pbx,
      objectId: targetId,
      phaseIsa: 'PBXFrameworksBuildPhase',
      fileRefId: refId,
      comment: '$name in Frameworks',
      key: name,
    );
  }
}

void _ensureFileInGroup(PbxProject pbx, {required String groupPath, required String filePath}) {
  final all = pbx.objects;
  final groupId = _groupId(pbx, groupPath);
  final children = (all[groupId]!['children']! as List).cast<String>();
  final name = filePath.split('/').last;
  if (children.any((id) => all[id]?['path'] == name)) return;
  final id = pbx.newId();
  pbx.addObjects(
    'PBXFileReference',
    '\t\t$id /* $name */ = {isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = $name; sourceTree = "<group>"; };\n',
  );
  pbx.addToList(groupId, 'children', '$id /* $name */,');
}

/// Adds a PBXBuildFile for [fileRefId] into the first build phase of [objectId]
/// matching [phaseIsa] (optionally filtered by phase name). Skips if a build
/// file for the same fileRef already exists in that phase.
void _ensureBuildFile(
  PbxProject pbx, {
  required String objectId,
  required String phaseIsa,
  String? phaseName,
  required String fileRefId,
  required String comment,
  required String key,
  bool embed = false,
}) {
  final all = pbx.objects;
  final phases = (all[objectId]!['buildPhases']! as List).cast<String>();
  final phaseId = phases.firstWhere(
    (id) =>
        all[id]?['isa'] == phaseIsa &&
        (phaseName == null || all[id]?['name'] == phaseName),
    orElse: () => throw StateError('No $phaseIsa${phaseName != null ? ' named $phaseName' : ''} on $objectId'),
  );
  final files = (all[phaseId]!['files']! as List? ?? const []).cast<String>();
  final buildFileId = files
      .map((line) => line.trim().split(' ').first)
      .firstWhere(
        (id) => all[id]?['fileRef'] == fileRefId,
        orElse: () => '',
      );
  if (buildFileId.isNotEmpty) return;

  final id = pbx.newId();
  final settings = embed ? '; settings = {ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy, ); }' : '';
  pbx.addObjects(
    'PBXBuildFile',
    '\t\t$id /* $comment */ = {isa = PBXBuildFile; fileRef = $fileRefId /* $key */$settings; };\n',
  );
  pbx.addToList(phaseId, 'files', '$id /* $comment */,');
}
