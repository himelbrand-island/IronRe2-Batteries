#!/bin/bash
set -euo pipefail

OS="$(uname)"

# ------------------------------
# Global Configuration
# ------------------------------

if [[ "$OS" == "Linux" ]]; then
  # For Linux, we leave target-specific variables unset globally.
  DYLIB_EXT="so"
  DYLIB_PREFIX="lib"
  NUM_PROC=$(nproc)
elif [[ "$OS" == "Darwin" ]]; then
  # For Darwin, we leave target-specific variables unset globally.
  DYLIB_EXT="dylib"
  DYLIB_PREFIX="lib"
  NUM_PROC=$(sysctl -n hw.logicalcpu)
else
  echo "This build script currently supports only Linux and macOS."
  exit 1
fi

# Company name used in packaging.
CRISP_GROUP="Crisp Thinking Group Ltd."

# ------------------------------
# Linux-specific Configuration
# ------------------------------
# When building on Linux, call this function with "x64" or "arm64" to
# set the environment variables and TARGET_RID/ARCH appropriately.
configure_linux_env() {
  local arch="$1"
  if [[ "$arch" == "x64" ]]; then
    export PKG_CONFIG_PATH="/usr/lib/x86_64-linux-gnu/pkgconfig:/usr/local/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
    TARGET_RID="linux-x64"
  elif [[ "$arch" == "arm64" ]]; then
    export PKG_CONFIG_PATH="/usr/lib/aarch64-linux-gnu/pkgconfig:/usr/local/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
    TARGET_RID="linux-arm64"
  else
    echo "Invalid Linux architecture: $arch"
    exit 1
  fi
  export CXXFLAGS="-std=c++17 -fPIC -O3 -g -I/usr/local/include"
  export LDFLAGS="-L/usr/local/lib"
  TARGET_ARCH=""  # CMAKE_OSX_ARCHITECTURES is not used on Linux.
}

# Maps the architecture of the current machine onto the names accepted by
# configure_linux_env. Used when no architecture is requested explicitly.
host_linux_arch() {
  local machine
  machine="$(uname -m)"
  case "$machine" in
    x86_64)
      echo "x64"
      ;;
    aarch64 | arm64)
      echo "arm64"
      ;;
    *)
      echo "Unsupported Linux architecture: $machine" >&2
      exit 1
      ;;
  esac
}

# ------------------------------
# Darwin-specific Configuration
# ------------------------------
# When building on Darwin, call this function with "x64" or "arm64" to
# set the environment variables and TARGET_RID/ARCH appropriately.
configure_darwin_env() {
  local arch="$1"
  if [[ "$arch" == "x64" ]]; then
    # Use the Intel Homebrew installation (requires you have installed it under Rosetta,
    # e.g. in /usr/local/Homebrew)
    export PKG_CONFIG_PATH="/usr/local/lib/pkgconfig"
    export CXXFLAGS="-std=c++17 -fPIC -O3 -g -I/usr/local/include"
    export LDFLAGS="-L/usr/local/lib"
    TARGET_RID="osx-x64"
    TARGET_ARCH="x86_64"
  elif [[ "$arch" == "arm64" ]]; then
    # Use the native Homebrew (installed at /opt/homebrew)
    export PKG_CONFIG_PATH="/opt/homebrew/lib/pkgconfig"
    export CXXFLAGS="-std=c++17 -fPIC -O3 -g -I/opt/homebrew/include"
    export LDFLAGS="-L/opt/homebrew/lib"
    TARGET_RID="osx-arm64"
    TARGET_ARCH="arm64"
  else
    echo "Invalid Darwin architecture: $arch"
    exit 1
  fi
}

# ------------------------------
# Helper Function
# ------------------------------
check_exit() {
  if [ "$1" -ne 0 ]; then
    echo "Process exited with code $1" >&2
    exit $1
  fi
}

# ------------------------------
# Unified Build Function
# ------------------------------
build_cre2() {
  local build_dir="bin/cre2/${TARGET_RID}"

  echo "=== Build Make (RID: ${TARGET_RID}, CMake Arch: ${TARGET_ARCH}) ==="
  cmake . -B "${build_dir}" \
    -DCMAKE_CXX_FLAGS="$CXXFLAGS" \
    -DCMAKE_EXE_LINKER_FLAGS="$LDFLAGS" \
    -DCMAKE_SHARED_LINKER_FLAGS="$LDFLAGS" \
    -DRID="${TARGET_RID}" \
    -DCMAKE_OSX_ARCHITECTURES="${TARGET_ARCH}" \
    -DDYLIB_EXT="$DYLIB_EXT" \
    -DDYLIB_PREFIX="$DYLIB_PREFIX"
  check_exit $?

  pushd "${build_dir}" > /dev/null
  echo "Running: make -j$(( NUM_PROC * 2 ))"
  make -j$(( NUM_PROC * 2 ))
  check_exit $?
  popd > /dev/null
}

pack_nuget() {
  echo "=== Get Version Number ==="
  mkdir -p bin/artifacts

  if [ ! -f "./.config/dotnet-tools.json" ]; then
    echo "No tool manifest found. Creating one..."
    dotnet new tool-manifest
    echo "Installing GitVersion.Tool as a local tool..."
    dotnet tool install GitVersion.Tool --version 6.1.0
  else
    echo "Tool manifest found. Restoring tools..."
    dotnet tool restore
  fi

  if ! command -v jq &> /dev/null; then
    echo "Error: 'jq' is required but not installed. Please install jq and try again."
    exit 1
  fi

  echo "Retrieving version from GitVersion..."
  json_output=$(dotnet tool run dotnet-gitversion /output json 2>&1 || true)
  echo "GitVersion output: $json_output"
  json_output=$(echo "$json_output" | sed -n '/^{/,$p')
  echo "Filtered JSON output: $json_output"
  version=$(echo "$json_output" | jq -r '.SemVer')
  if [ -z "$version" ]; then
    echo "Error: Failed to retrieve version from GitVersion."
    exit 1
  fi
  echo "Version determined: $version"

  echo "=== Packing NuGet Package ==="
  mkdir -p bin/artifacts
  echo "BatteryPackage.${OS}.csproj"
  echo "Packaging version: $version"
  dotnet pack BatteryPackage.${OS}.csproj -c Release -o bin/artifacts/ \
    -p:PackageVersion="$version" -p:Company="$CRISP_GROUP"
  check_exit $?
}

clean() {
  echo "=== Cleaning Build Artifacts ==="
  rm -rf bin/
  pushd thirdparty/re2 > /dev/null
  make clean
  popd > /dev/null
}

# Builds the native library for the requested architecture. On Linux the
# architecture defaults to the one of the current machine, on Darwin it is
# selected below.
build_all() {
  local arch="${1:-}"
  if [[ "$OS" == "Darwin" ]]; then
    # Build for Intel (x64). Make sure your CI environment has the Intel Homebrew installed (usually at /usr/local).
    # configure_darwin_env "x64"
    # build_cre2

    # Then build for Apple Silicon (arm64).
    configure_darwin_env "arm64"
    build_cre2
  else
    configure_linux_env "${arch:-$(host_linux_arch)}"
    build_cre2
  fi
}

# ------------------------------
# Main Entry Point
# ------------------------------
# Usage: ./build.sh [Default|Build|Pack|Clean] [arch]
#
#   Default  Build the native library and pack the NuGet package.
#   Build    Build the native library only.
#   Pack     Pack the NuGet package only, from libraries already in bin/cre2.
#   Clean    Remove the build artifacts.
#
# The optional second argument selects the architecture to build ("x64" or
# "arm64") and is honoured on Linux. Splitting Build from Pack allows the
# Linux package to be assembled from libraries built on separate machines.
main() {
  TARGET="${1:-Default}"
  ARCH="${2:-}"
  case "$TARGET" in
    Clean)
      clean
      ;;
    Build)
      build_all "$ARCH"
      ;;
    Pack)
      pack_nuget
      ;;
    *)
      build_all "$ARCH"
      pack_nuget
      ;;
  esac
}

main "$@"
