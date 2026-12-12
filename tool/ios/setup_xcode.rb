#!/usr/bin/env ruby
# Wires the PacketTunnel app-extension target into Runner.xcodeproj and
# attaches Runner.entitlements, Libbox.xcframework and the Rust
# libhashvpn_ffi.dylib. Run by .github/workflows/ios.yml before
# `flutter build ios`.
#
# Prerequisites (CI provides):
#   apps/flutter/ios/Frameworks/Libbox.xcframework   (unzipped release zip)
#   apps/flutter/ios/Runner/libhashvpn_ffi.dylib     (cargo aarch64-apple-ios)
require 'xcodeproj'

IOS_DIR = File.expand_path('../../apps/flutter/ios', __dir__)
PROJECT_PATH = File.join(IOS_DIR, 'Runner.xcodeproj')
EXT_BUNDLE_ID = 'dev.hashvpn.hashvpn.PacketTunnel'
DEPLOYMENT_TARGET = '15.0'

project = Xcodeproj::Project.open(PROJECT_PATH)
runner = project.targets.find { |t| t.name == 'Runner' } or abort 'Runner target not found'
abort 'PacketTunnel target already exists' if project.targets.any? { |t| t.name == 'PacketTunnel' }

fw_path = File.join(IOS_DIR, 'Frameworks', 'Libbox.xcframework')
abort "Libbox.xcframework not found at #{fw_path} (download Libbox.xcframework.zip first)" unless File.directory?(fw_path)
dylib_path = File.join(IOS_DIR, 'Runner', 'libhashvpn_ffi.dylib')
abort "libhashvpn_ffi.dylib not found at #{dylib_path} (cargo build --target aarch64-apple-ios first)" unless File.file?(dylib_path)

# --- PacketTunnel extension target -------------------------------------
ext = project.new_target(:app_extension, 'PacketTunnel', :ios, DEPLOYMENT_TARGET)

ext_group = project.main_group.children.find { |c| c.display_name == 'PacketTunnel' } ||
            project.main_group.new_group('PacketTunnel', 'PacketTunnel')
%w[PacketTunnelProvider.swift PlatformInterface.swift].each do |name|
  ext.add_file_references([ext_group.new_file(name)])
end

# Inherit Runner's xcconfigs so FLUTTER_BUILD_NAME/NUMBER resolve.
runner.build_configurations.each do |rc|
  ec = ext.build_configurations.find { |c| c.name == rc.name }
  ec&.base_configuration_reference = rc.base_configuration_reference
end

ext.build_configurations.each do |c|
  s = c.build_settings
  s['PRODUCT_BUNDLE_IDENTIFIER'] = EXT_BUNDLE_ID
  s['INFOPLIST_FILE'] = 'PacketTunnel/Info.plist'
  s['CODE_SIGN_ENTITLEMENTS'] = 'PacketTunnel/PacketTunnel.entitlements'
  s['SWIFT_VERSION'] = '5.0'
  s['IPHONEOS_DEPLOYMENT_TARGET'] = DEPLOYMENT_TARGET
  s['TARGETED_DEVICE_FAMILY'] = '1,2'
  s['SKIP_INSTALL'] = 'YES'
  s['APPLICATION_EXTENSION_API_ONLY'] = 'YES'
  s['LD_RUNPATH_SEARCH_PATHS'] = '$(inherited) @executable_path/Frameworks @executable_path/../../Frameworks'
  s['CODE_SIGN_STYLE'] = 'Automatic'
end

# --- Libbox.xcframework: link into both targets, embed once in Runner ---
frameworks_group = project.main_group.children.find { |c| c.display_name == 'Frameworks' } ||
                   project.main_group.new_group('Frameworks', 'Frameworks')
fw_ref = frameworks_group.new_reference('Libbox.xcframework')
fw_ref.last_known_file_type = 'wrapper.xcframework'
ext.frameworks_build_phase.add_file_reference(fw_ref)
runner.frameworks_build_phase.add_file_reference(fw_ref)

embed_frameworks = runner.build_phases.find do |p|
  p.isa == 'PBXCopyFilesBuildPhase' && p.name == 'Embed Frameworks'
end
if embed_frameworks
  build_file = embed_frameworks.add_file_reference(fw_ref)
  build_file.settings = { 'ATTRIBUTES' => %w[CodeSignOnCopy RemoveHeadersOnCopy] }
else
  warn 'WARN: no "Embed Frameworks" phase on Runner — Libbox.framework will not be embedded'
end

# --- Rust FFI dylib → Runner bundle root --------------------------------
runner_group = project.main_group.children.find { |c| c.display_name == 'Runner' } ||
               project.main_group
if runner.resources_build_phase
  runner.resources_build_phase.add_file_reference(runner_group.new_reference('libhashvpn_ffi.dylib'))
end

# --- Runner entitlements + deployment target -----------------------------
runner.build_configurations.each do |c|
  c.build_settings['CODE_SIGN_ENTITLEMENTS'] = 'Runner/Runner.entitlements'
  c.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = DEPLOYMENT_TARGET
end
project.targets.each do |t|
  t.build_configurations.each do |c|
    c.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = DEPLOYMENT_TARGET
  end
end

# --- Embed the appex + target dependency ---------------------------------
embed_appex = runner.build_phases.find do |p|
  p.isa == 'PBXCopyFilesBuildPhase' && p.name == 'Embed App Extensions'
end
unless embed_appex
  embed_appex = project.new(Xcodeproj::Project::Object::PBXCopyFilesBuildPhase)
  embed_appex.name = 'Embed App Extensions'
  embed_appex.dst_subfolder_spec = '13' # PlugIns
  runner.build_phases << embed_appex
end
embed_appex.add_file_reference(ext.product_reference)
runner.add_dependency(ext)

project.save
puts 'PacketTunnel target wired into Runner.xcodeproj'
