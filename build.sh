#!/usr/bin/env bash
set -euo pipefail
root=$PWD
url=https://downloads.immortalwrt.org/releases/25.12-SNAPSHOT/targets/x86/64
fetch() { curl -fLsS --retry 4 --retry-all-errors "$1" -o "$2"; }
if [[ $1 == prepare ]]; then
  mkdir inputs
  cd inputs
  fetch "$url/sha256sums" sha256sums
  for name in sdk imagebuilder; do
    awk -v p="immortalwrt-$name-" '{sub(/^\*/, "", $2); if(index($2,p)==1 && $2 ~ /Linux-x86_64.tar.zst$/) print $1," "$2}' sha256sums > "$name.sum"
    test "$(wc -l < "$name.sum")" -eq 1
    cat "$name.sum"
  done
  for repo in immortalwrt/packages immortalwrt/luci Openwrt-Passwall/openwrt-passwall-packages Openwrt-Passwall/openwrt-passwall2; do
    branch=main
    [[ $repo != immortalwrt/* ]] || branch=openwrt-25.12
    git ls-remote --exit-code "https://github.com/$repo.git" "refs/heads/$branch" | awk -v r="$repo" '{print r,$1}' >> sources.txt
  done
  test "$(wc -l < sources.txt)" -eq 4
  cat sources.txt >> "$GITHUB_STEP_SUMMARY"
  exit
fi
mkdir output work
sudo apt-get update -qq
if [[ $1 == image ]]; then
  sudo apt-get install -y --no-install-recommends qemu-utils
  qemu-img --version
fi
sudo apt-get install -y build-essential clang flex bison gawk gettext libncurses-dev libssl-dev python3-setuptools python3-pyelftools rsync unzip zstd libelf-dev swig libfuse2t64
df -h .
tool=sdk
[[ $1 != image ]] || tool=imagebuilder
file=$(awk '{print $2}' "inputs/$tool.sum")
fetch "$url/$file" "$file"
sha256sum -c "inputs/$tool.sum"
tar --zstd -xf "$file" -C work --strip-components=1
cd work
if [[ $tool == sdk ]]; then
  # SDK may not define base. Lua and its headers come from the core tree.
  echo 'src-git base https://github.com/immortalwrt/immortalwrt.git;openwrt-25.12' > feeds.conf
  while read -r repo rev; do
    case "$repo" in
      */openwrt-passwall-packages) feed=passwall_packages ;;
      */openwrt-passwall2) feed=passwall2 ;;
      *) feed=${repo##*/} ;;
    esac
    printf 'src-git %s https://github.com/%s.git^%s\n' "$feed" "$repo" "$rev" >> feeds.conf
  done < "$root/inputs/sources.txt"
  cat feeds.conf
  ./scripts/feeds update -a
  test -f feeds/packages/lang/golang/golang1.27/Makefile
  for pkg in xray-core sing-box geoview; do
    mf=feeds/passwall_packages/$pkg/Makefile
    sed -i 's|^PKG_BUILD_DEPENDS:=golang/host$|PKG_BUILD_DEPENDS:=golang1.27/host|' "$mf"
    grep -E '^PKG_VERSION:=' "$mf"
    grep -F 'golang1.27/host' "$mf"
  done
  ./scripts/feeds update -i passwall_packages
  ./scripts/feeds install -p passwall_packages xray-core sing-box geoview chinadns-ng tcping v2ray-geoip v2ray-geosite
  ./scripts/feeds install -p packages golang1.27
  if [[ $1 == plugins ]]; then
    ./scripts/feeds install -p base lua liblua
    test -f package/feeds/base/lua/Makefile
    ./scripts/feeds install -p packages dkjson
    test -f package/feeds/packages/dkjson/Makefile
    # Let ImageBuilder resolve runtime dependencies such as curl.
    mkdir -p package/feeds/{luci,passwall2}
    ln -sfn "$PWD/feeds/luci/modules/luci-base" package/feeds/luci/luci-base
    ln -sfn "$PWD/feeds/passwall2/luci-app-passwall2" package/feeds/passwall2/luci-app-passwall2
    test -f package/feeds/passwall2/luci-app-passwall2/Makefile
  fi
  for pkg in xray-core sing-box geoview; do
    test "$(realpath package/feeds/passwall_packages/$pkg)" = "$(realpath feeds/passwall_packages/$pkg)"
  done
  cat > .config <<'CONFIG'
# CONFIG_ALL is not set
# CONFIG_ALL_KMODS is not set
# CONFIG_ALL_NONSHARED is not set
CONFIG_LUCI_LANG_zh_Hans=y
# CONFIG_LUCI_SRCDIET is not set
# CONFIG_LUCI_CSSTIDY is not set
# CONFIG_LUCI_JSMIN is not set
CONFIG_PACKAGE_luci-i18n-passwall2-zh-cn=m
CONFIG_PACKAGE_luci-app-passwall2=m
CONFIG_PACKAGE_luci-app-passwall2_Basic_Core_All=y
CONFIG_PACKAGE_luci-app-passwall2_Nftables_Transparent_Proxy=y
CONFIG_PACKAGE_xray-core=m
CONFIG_PACKAGE_sing-box=m
CONFIG_PACKAGE_geoview=m
CONFIG
  make defconfig 2>&1 | tee config.log
  if grep -q 'recursive dependency detected' config.log; then exit 1; fi
  build() {
    local target="package/feeds/$1/$2/compile"
    make -j4 "$target" || make -j1 V=s "$target"
    df -h .
  }
  if [[ $1 == xray ]]; then
    build passwall_packages xray-core
    names=(xray-core)
  else
    make -j4 package/feeds/base/lua/host/compile package/feeds/luci/luci-base/host/compile
    build passwall2 luci-app-passwall2
    for pkg in sing-box geoview chinadns-ng tcping v2ray-geodata; do
      build passwall_packages "$pkg"
    done
    names=(sing-box geoview chinadns-ng tcping v2ray-geoip v2ray-geosite luci-app-passwall2 luci-i18n-passwall2-zh-cn)
  fi
  for name in "${names[@]}"; do
    find bin/packages -name "$name-[0-9]*.apk" -exec cp {} "$root/output/" \;
    ls "$root/output/$name"-[0-9]*.apk
  done
  exit
fi
mkdir -p packages files/etc/uci-defaults
cp "$root"/local-apks/*.apk packages/
cat > files/etc/uci-defaults/99-custom-lan <<'LAN'
#!/bin/sh
uci set network.lan.ipaddr='172.16.0.2'
uci set network.lan.netmask='255.255.255.0'
uci commit network
LAN
chmod +x files/etc/uci-defaults/99-custom-lan
pkgs='luci luci-i18n-base-zh-cn luci-theme-argon luci-app-ddns ddns-scripts-cloudflare curl ca-bundle luci-app-upnp luci-app-autoreboot luci-proto-wireguard wireguard-tools kmod-wireguard -dnsmasq dnsmasq-full -ip-tiny ip-full kmod-nft-tproxy kmod-nft-socket kmod-nft-nat nftables'
extras=(
  grub2
  grub2-efi
  haproxy
  luci-i18n-autoreboot-zh-cn
  luci-i18n-ddns-zh-cn
  luci-i18n-firewall-zh-cn
  luci-i18n-package-manager-zh-cn
  luci-i18n-upnp-zh-cn
)
pkgs+=" ${extras[*]}"
for f in "$root"/local-apks/*.apk; do
  base=$(basename "$f" .apk)
  name=$(sed -E 's/-[0-9][^-]*(-r[0-9]+)?$//' <<< "$base")
  pkgs+=" $name=${base#"$name"-}"
  echo "$name $base" >> "$root/expected.txt"
done
echo "$pkgs"
# Reset FormatPackages version for each package, including unpinned defaults.
sed -i '/^define FormatPackages$/,/^endef$/s/$(eval pkg_name:=/$(eval pkg_ver:=)$(eval pkg_name:=/' Makefile
grep -F '$(eval pkg_ver:=)$(eval pkg_name:=' Makefile
# Only publish raw BIOS and UEFI images; skip optional disk conversions and ISO.
sed -i -E '/^CONFIG_(ISO|QCOW2|VDI|VMDK|VHDX)_IMAGES=y$/d' .config
grep -Fx 'CONFIG_GRUB_IMAGES=y' .config
grep -Fx 'CONFIG_GRUB_EFI_IMAGES=y' .config
make image PROFILE=generic ROOTFS_PARTSIZE=1024 ROOTFS_FILESYSTEM=squashfs FILES="$PWD/files" PACKAGES="$pkgs" V=s
cd bin/targets/x86/64
for suffix in combined combined-efi; do
  gzip -t *squashfs-$suffix.img.gz
  cp *squashfs-$suffix.img.gz "$root/output/"
done
cp *.manifest "$root/output/"
cd "$root/output"
while read -r name base; do
  awk -v n="$name" -v b="$base" '$1==n && n "-" $NF==b {ok=1} END {exit !ok}' *.manifest ||
    { echo "SDK package mismatch: $base"; exit 1; }
done < "$root/expected.txt"
for p in "${extras[@]}" xray-core sing-box geoview luci-app-passwall2 luci-app-upnp luci-app-autoreboot luci-proto-wireguard wireguard-tools ddns-scripts-cloudflare; do
  grep -hE "^$p[[:space:]]" *.manifest >> "$GITHUB_STEP_SUMMARY" ||
    { echo "Missing firmware package: $p"; exit 1; }
done
cp ../inputs/{sources.txt,*.sum} .
sha256sum *.img.gz > SHA256SUMS
