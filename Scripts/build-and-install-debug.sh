#!/bin/sh
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
project_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
derived_data="$project_dir/.derived-data"
built_app="$derived_data/Build/Products/Debug/Still.app"
installed_app="/Applications/Still.app"

xcodebuild \
    -project "$project_dir/Still.xcodeproj" \
    -scheme Still \
    -configuration Debug \
    -derivedDataPath "$derived_data" \
    build

if [ ! -x "$built_app/Contents/MacOS/Still" ]; then
    echo "error: Xcode did not produce the expected Still.app" >&2
    exit 70
fi

# The Debug main executable may only be a loader. Compare the entire bundle,
# including Still.debug.dylib, StillCore.framework, metadata and resources.
if ! /usr/bin/ruby -rfind -rfileutils -e '
  left, right = ARGV
  inventory = lambda do |root|
    Find.find(root).map { |path| path.delete_prefix(root + "/") }.reject { |p| p == root }.sort
  end
  paths = inventory.call(left)
  abort("bundle file lists differ") unless paths == inventory.call(right)
  paths.each do |relative|
    a, b = File.join(left, relative), File.join(right, relative)
    sa, sb = File.lstat(a), File.lstat(b)
    abort("bundle types differ: #{relative}") unless sa.ftype == sb.ftype
    # Inspect link text only. Never follow framework links or directory loops.
    equal = if sa.symlink?
      File.readlink(a) == File.readlink(b)
    elsif sa.file?
      sa.mode == sb.mode && FileUtils.compare_file(a, b)
    else
      sa.directory?
    end
    abort("bundle content differs: #{relative}") unless equal
  end
' "$built_app" "$installed_app"; then
    echo "error: /Applications/Still.app does not match the Debug product" >&2
    exit 74
fi

echo "$built_app"
echo "$installed_app"
echo "Debug product and installed bundle match."
