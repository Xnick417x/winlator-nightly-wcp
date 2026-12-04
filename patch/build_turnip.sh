#!/bin/bash -e

green='\033[0;32m'
red='\033[0;31m'
nocolor='\033[0m'
deps="git meson ninja patchelf unzip curl pip3 flex bison zip glslangValidator wget patch ccache"
workdir="$(pwd)/turnip_workdir"
ndkver="android-ndk-r29"
ndk="$workdir/$ndkver/toolchains/llvm/prebuilt/linux-x86_64/bin"
sdkver="34"

# VARIANT can be: a6xx-a7xx, a8xx
variant="${VARIANT:-a6xx-a7xx}"

# MANDATE: ALWAYS pull absolute latest upstream Mesa main for true Nightlys
mesasrc="https://gitlab.freedesktop.org/mesa/mesa.git"
mesabranch="main"
srcfolder="mesa-true-nightly-$variant"

run_all(){
	echo -e "${green}====== Begin building TU ${variant} V${BUILD_VERSION}! ======${nocolor}"
	check_deps
	prepare_workdir
	apply_master_nightly_patches
	build_lib_for_android
}

check_deps(){
	echo "Checking system for required Dependencies ..."
	for deps_chk in $deps; do
		if command -v "$deps_chk" >/dev/null 2>&1 ; then
			echo -e "$green - $deps_chk found $nocolor"
		else
			echo -e "$red - $deps_chk not found, can't continue. $nocolor"
			deps_missing=1
		fi
	done

	if [ "$deps_missing" == "1" ]; then
		echo "Please install missing dependencies" && exit 1
	fi

	echo "Installing python Mako dependency..."
	pip3 install --break-system-packages mako pyyaml packaging &> /dev/null || true
}

prepare_workdir(){
	echo "Preparing work directory..."
	mkdir -p "$workdir" && cd "$workdir"

	if [ ! -d "$ndkver" ]; then
		echo "Downloading android-ndk from google server..."
		curl -sL https://dl.google.com/android/repository/"$ndkver"-linux.zip --output "$ndkver"-linux.zip &> /dev/null
		echo "Extracting android-ndk..."
		unzip -q "$ndkver"-linux.zip &> /dev/null
	fi

	echo "Downloading upstream Mesa source (main)..."
	if [ ! -d "$srcfolder" ]; then
		git clone "$mesasrc" --depth 200 -b "$mesabranch" "$srcfolder"
	fi
}

apply_master_nightly_patches(){
	cd "$workdir/$srcfolder"
	git config --global user.email "builder@localhost"
	git config --global user.name "Builder"

	# 1. Apply COMPREHENSIVE Community Patches (only if they apply cleanly without conflict markers)
	if [[ "$variant" == *"a8xx"* ]]; then
		echo "Checking Master A8xx Nightly patch..."
		if git apply --check --whitespace=nowarn "../../patch/a8xx_master_nightly.patch" 2>/dev/null; then
			git apply --whitespace=nowarn "../../patch/a8xx_master_nightly.patch"
		else
			echo "Notice: a8xx_master_nightly.patch skipped (already upstreamed or conflicts with current Mesa main)"
		fi
	else
		echo "Checking A6xx Clean Nightly patch..."
		if git apply --check --whitespace=nowarn "../../patch/a6xx_clean_nightly.patch" 2>/dev/null; then
			git apply --whitespace=nowarn "../../patch/a6xx_clean_nightly.patch"
		else
			echo "Notice: a6xx_clean_nightly.patch skipped (already upstreamed or conflicts with current Mesa main)"
		fi
	fi

	# 2. Apply Your Custom 16g Scissor Clamp fix
	echo "Applying 16g scissor clamp fix..."
	sed -i 's/#define MAX_VIEWPORT_SIZE (1 << 14)/#define MAX_VIEWPORT_SIZE 16384/g' src/freedreno/vulkan/tu_common.h || true

	# 3. Apply Your Custom Registry Size fix (128 -> 96)
	echo "Applying registry size fix (128 -> 96)..."
	sed -i 's/reg_size_vec4 = 128/reg_size_vec4 = 96/g' src/freedreno/common/freedreno_devices.py || true

	# 4. Apply Steven's A7xx preamble fix
	if ! grep -q "has_early_preamble = False" src/freedreno/common/freedreno_devices.py; then
		echo "Applying A7xx preamble fix..."
		sed -i '/a7xx_gen1 = GPUProps(/a \        has_early_preamble = False,' src/freedreno/common/freedreno_devices.py || true
	fi

	# 5. Apply manual extra patch if provided (this covers your manual tweaks)
	if [ -n "$EXTRA_PATCH" ] && [ -f "../../$EXTRA_PATCH" ]; then
		echo "Applying manual extra patch: $EXTRA_PATCH"
		if git apply --check --whitespace=nowarn "../../$EXTRA_PATCH" 2>/dev/null; then
			git apply --whitespace=nowarn "../../$EXTRA_PATCH"
		else
			echo "Warning: manual extra patch $EXTRA_PATCH did not apply cleanly, skipping"
		fi
	fi
}

build_lib_for_android(){
	cd "$workdir/$srcfolder"
	echo "==== Compiling True Upstream Nightly ===="

	GITHASH=$(git rev-parse --short HEAD)
	MESA_VERSION=$(cat VERSION 2>/dev/null | sed 's/-devel.*//' | tr -d '[:space:]' || echo "unknown")

	cat <<EOF >"android-aarch64.txt"
[binaries]
ar = '$ndk/llvm-ar'
c = ['ccache', '$ndk/aarch64-linux-android$sdkver-clang']
cpp = ['ccache', '$ndk/aarch64-linux-android$sdkver-clang++', '-fno-exceptions', '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '--start-no-unused-arguments', '-static-libstdc++', '--end-no-unused-arguments']
c_ld = 'lld'
cpp_ld = 'lld'
strip = '$ndk/llvm-strip'
pkg-config = ['env', 'PKG_CONFIG_LIBDIR=$ndk/pkg-config', '/usr/bin/pkg-config']

[built-in options]
c_args = ['-Wno-error', '-Wno-deprecated-declarations', '-Wno-incompatible-pointer-types-discards-qualifiers', '-Wno-incompatible-pointer-types']
cpp_args = ['-Wno-error', '-Wno-deprecated-declarations', '-Wno-incompatible-pointer-types-discards-qualifiers', '-Wno-incompatible-pointer-types']

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8'
endian = 'little'
EOF

	cat <<EOF >"native.txt"
[binaries]
c = ['ccache', 'gcc']
cpp = ['ccache', 'g++']
ar = 'ar'
strip = 'strip'
EOF

	RECONF_ARG=""
	if [ -f "build-android-aarch64/build.ninja" ]; then
		RECONF_ARG="--reconfigure"
	fi

	meson setup build-android-aarch64 \
		--cross-file "android-aarch64.txt" \
		--native-file "native.txt" \
		--prefix /tmp/turnip-$variant \
		-Dbuildtype=release \
		-Db_lto=false \
		-Dstrip=true \
		-Dplatforms=android \
		-Dvideo-codecs= \
		-Dplatform-sdk-version=$sdkver \
		-Dandroid-stub=true \
		-Dgallium-drivers= \
		-Dvulkan-drivers=freedreno \
		-Dvulkan-beta=true \
		-Dfreedreno-kmds=kgsl \
		-Degl=disabled \
		-Dglx=disabled \
		-Dzstd=disabled \
		-Dspirv-tools=disabled \
		-Dwerror=false \
		-Dandroid-libbacktrace=disabled \
		$RECONF_ARG

	echo "Compiling build files..."
	ninja -C build-android-aarch64 install

	LIB_SO=$(find /tmp/turnip-$variant -name libvulkan_freedreno.so | head -n 1)
	if [ -z "$LIB_SO" ] || ! [ -f "$LIB_SO" ]; then
		echo -e "${red}Build failed!${nocolor}" && exit 1
	fi

	echo "Making the archive..."
	cd "$(dirname "$LIB_SO")"

	NAME="Mesa Turnip ${MESA_VERSION}-${GITHASH}"
	if [[ "$variant" == *"a8xx"* ]]; then
		DESC="True Nightly: Upstream Mesa + DiskDVD Master Tuning + FSR extension."
	else
		DESC="True Nightly: Upstream Mesa + Whitebelyash Clean-26 logic."
	fi

	cat <<EOF >"meta.json"
{
  "schemaVersion": 1,
  "name": "$NAME",
  "description": "$DESC",
  "author": "Xnick417x",
  "packageVersion": "1",
  "vendor": "Mesa",
  "driverVersion": "Vulkan 1.4.335",
  "minApi": 28,
  "libraryName": "libvulkan_freedreno.so"
}
EOF
	zip -q "/tmp/mesa-turnip-$variant-V${BUILD_VERSION}.zip" libvulkan_freedreno.so meta.json
	cd - > /dev/null

	if ! [ -f "/tmp/mesa-turnip-$variant-V${BUILD_VERSION}.zip" ]; then
		echo -e "${red}Failed to pack the archive!${nocolor}"
	else
		cp "/tmp/mesa-turnip-$variant-V${BUILD_VERSION}.zip" "$workdir/"
		echo -e "${green}Build completed successfully!${nocolor}"
	fi
}

run_all
