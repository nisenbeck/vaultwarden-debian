#!/usr/bin/env bash

set -e

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
SRC="$DIR/git"
DST="$DIR/dist"

OS_VERSION_NAME="bullseye"
DB_TYPE="sqlite"
SYSTEMD_DB="true"
ARCH_DIR="amd64"
PACKAGENAME="vaultwarden"
PACKAGEDIR="vaultwarden"
SERVICEUSER="vaultwarden"
EXECUTABLENAME="$PACKAGEDIR"

while getopts ":r:o:d:a:p:i:u:e:s" opt; do
  case $opt in
    r) REF="$OPTARG"
    ;;
    o) OS_VERSION_NAME="$OPTARG"
    ;;
    d) DB_TYPE="$OPTARG"
    ;;
    a) ARCH_DIR="$OPTARG"
    ;;
    p) PACKAGENAME="$OPTARG"
    ;;
    i) PACKAGEDIR="$OPTARG"
    ;;
    u) SERVICEUSER="$OPTARG"
    ;;
    e) EXECUTABLENAME="$OPTARG"
    ;;
    s) SYSTEMD_DB="false"
    ;;
    \?) echo "Invalid option -$OPTARG" >&2 ; exit
    ;;
  esac
done
if [ -z "$REF" ]; then REF=$(curl -s https://api.github.com/repos/dani-garcia/vaultwarden/releases/latest | grep -oP '"tag_name":\s*"\K[^"]+'); fi
ARCH=$ARCH_DIR

VAULTWARDEN_DEPS="libc6"

# mysql and postgresql need additional libraries. Sqlite support is built into the vaultwarden binary
case $DB_TYPE in
  mysql)
    VAULTWARDEN_DEPS="$VAULTWARDEN_DEPS, libmariadb3"
    RECOMMENDS="mariadb-server"
    ;;

  postgresql)
    VAULTWARDEN_DEPS="$VAULTWARDEN_DEPS, libpq5"
    RECOMMENDS="postgresql"
    ;;
esac

# Clone vaultwarden
if [ ! -d "$SRC" ]; then
  git clone https://github.com/dani-garcia/vaultwarden.git "$SRC"
fi
pushd "$SRC" || exit
CREF="$(git branch | grep "\*" | cut -d ' ' -f2)"
if [ "$CREF" != "$REF" ]; then
  git fetch || exit
  git checkout "$REF" --force || exit
else
  git pull || exit
fi
git clean -d -f || exit
popd || exit

DEBIANDIR="$SRC/debian"
mkdir -p "$DEBIANDIR"
echo "!debian" >> "$SRC/.dockerignore"

SEDCOMMANDS="
s/@@PACKAGENAME@@/$PACKAGENAME/g
s/@@PACKAGEDIR@@/$PACKAGEDIR/g
s/@@SERVICEUSER@@/$SERVICEUSER/g
s/@@EXECUTABLENAME@@/$EXECUTABLENAME/g
"

# Prepare EnvFile
CONFIG="$DEBIANDIR/config.env"
cp "$SRC/.env.template" "$CONFIG"
sed -i "s#\# DATA_FOLDER=data#DATA_FOLDER=/var/lib/$PACKAGEDIR#" "$CONFIG"
sed -i "s#\# WEB_VAULT_FOLDER=web-vault/#WEB_VAULT_FOLDER=/usr/share/$PACKAGEDIR/web-vault/#" "$CONFIG"
sed -i "s/Uncomment any of the following lines to change the defaults/Uncomment any of the following lines to change the defaults\n\n## Warning\n## The default systemd-unit does not allow any custom directories.\n## Be sure to check if the service has appropriate permissions before you set custom paths./g" "$CONFIG"

# Prepare conffiles
sed conffiles.dist > "$DEBIANDIR/conffiles" -f <( echo "$SEDCOMMANDS" ) || exit
chmod 644 "$DEBIANDIR/conffiles"

# Prepare postinst
sed postinst.dist > "$DEBIANDIR/postinst" -f <( echo "$SEDCOMMANDS" ) || exit
chmod 755 "$DEBIANDIR/postinst"

# Prepare postrm
sed postrm.dist > "$DEBIANDIR/postrm" -f <( echo "$SEDCOMMANDS" ) || exit
chmod 755 "$DEBIANDIR/postrm"

# Prepare prerm
sed prerm.dist > "$DEBIANDIR/prerm" -f <( echo "$SEDCOMMANDS" ) || exit
chmod 755 "$DEBIANDIR/prerm"

mkdir -p "$DST"

# Prepare Dockerfile
pushd "$SRC/docker" || exit
make
popd || exit
sed "$DIR/patch/$ARCH_DIR/Dockerfile.patch" -f <( echo "$SEDCOMMANDS" ) | \
patch "$SRC/docker/Dockerfile.debian" --verbose -o "$DIR/Dockerfile" || \
exit

# Replace OS version in Dockerfile (supports bookworm, trixie, bullseye, etc.)
sed -i "s/\(rust:[0-9.]*-slim-\)[a-z]*/\1${OS_VERSION_NAME}/g" "$DIR/Dockerfile"
sed -i "s/\(debian:\)[a-z]*-slim/\1${OS_VERSION_NAME}-slim/g" "$DIR/Dockerfile"

if [ "$OS_VERSION_NAME" = "bullseye" ]; then
    # Pin to the newest published -slim-bullseye rust tag (bullseye is EOL upstream)
    LATEST_BULLSEYE_RUST=$(curl -s "https://registry.hub.docker.com/v2/repositories/library/rust/tags?page_size=300&name=slim-bullseye" \
        | grep -oP '"name":\s*"\K[0-9]+\.[0-9]+\.[0-9]+-slim-bullseye' \
        | sed 's/-slim-bullseye$//' \
        | sort -V | tail -1)
    if [ -n "$LATEST_BULLSEYE_RUST" ]; then
        echo "[INFO] bullseye rust image is frozen upstream - pinning build toolchain to rust $LATEST_BULLSEYE_RUST"
        sed -i "s/rust:[0-9.]*-slim-bullseye/rust:${LATEST_BULLSEYE_RUST}-slim-bullseye/" "$DIR/Dockerfile"
    else
        echo "[WARN] could not determine a published bullseye rust tag; build may fail" >&2
    fi

    # Repoint apt at archive.debian.org/snapshot.debian.org (deb.debian.org dropped bullseye-security)
    SOURCES_SNIPPET="$DIR/.bullseye-sources.dockerfile-snippet"
    cat > "$SOURCES_SNIPPET" <<'EOF'
RUN set -eux; \
    echo 'deb http://archive.debian.org/debian bullseye main contrib non-free' > /etc/apt/sources.list; \
    echo 'deb http://archive.debian.org/debian bullseye-updates main contrib non-free' >> /etc/apt/sources.list; \
    echo 'deb [check-valid-until=no] http://snapshot.debian.org/archive/debian-security/20260830T000000Z bullseye-security main contrib non-free' >> /etc/apt/sources.list
EOF
    sed -i "/^COPY --from=xx \/ \/\$/r $SOURCES_SNIPPET" "$DIR/Dockerfile"
    rm -f "$SOURCES_SNIPPET"

    # Request libgcc-10-dev directly (xx-c-essentials misdetects gcc-12 on bullseye)
    sed -i "s/xx-c-essentials/libc6-dev libgcc-10-dev/" "$DIR/Dockerfile"
fi

# Prepare Controlfile
CONTROL="$DEBIANDIR/control"
cp "$DIR/control.dist" "$CONTROL"
sed -i "s/@@PACKAGENAME@@/$PACKAGENAME/g" "$CONTROL"
sed -i "s/@@VAULTWARDEN_DEPS@@/$VAULTWARDEN_DEPS/g" "$CONTROL"
sed -i "s/Version:.*/Version: $REF-1-$OS_VERSION_NAME/" "$CONTROL"
sed -i "s/Architecture:.*/Architecture: $ARCH/" "$CONTROL"
if [ -n "$RECOMMENDS" ]; then
  echo "Recommends: $RECOMMENDS" >> "$CONTROL"
fi

# Prepare Systemd-unit
SYSTEMD_UNIT="$DEBIANDIR/$EXECUTABLENAME.service"
sed "$DIR/service.dist" > "$SYSTEMD_UNIT" -f <( echo "$SEDCOMMANDS" ) || exit
if [ "$SYSTEMD_DB" = true ] && [ "$DB_TYPE" = "mysql" ]; then
  sed -i "s/After=network.target/After=network.target mysqld.service\nRequires=mysqld.service/g" "$SYSTEMD_UNIT"
elif [ "$SYSTEMD_DB" = true ] && [ "$DB_TYPE" = "postgresql" ]; then
  sed -i "s/After=network.target/After=network.target postgresql.service\nRequires=postgresql.service/g" "$SYSTEMD_UNIT"
fi

# Prepare sysusers
sed sysusers.conf > "$DEBIANDIR/sysusers.conf" -f <( echo "$SEDCOMMANDS" ) || exit
chmod 644 "$DEBIANDIR/sysusers.conf"

# Prepare tmpfiles
sed tmpfiles.conf > "$DEBIANDIR/tmpfiles.conf" -f <( echo "$SEDCOMMANDS" ) || exit
chmod 644 "$DEBIANDIR/tmpfiles.conf"

CARGO_FEATURES="$DB_TYPE"
# Upstream removed OpenSSL (and the vendored_openssl feature) in favor of rustls/aws-lc-rs,
# so only enable it for older refs that still define the feature.
if [ "$OS_VERSION_NAME" = "bullseye" ] && grep -q '^vendored_openssl *=' "$SRC/Cargo.toml"; then
    echo "[INFO] Bullseye detected - enabling vendored_openssl for OpenSSL 3 compatibility"
    CARGO_FEATURES="$DB_TYPE,vendored_openssl"

    perl -i -pe 'print "# Install build dependencies for vendored OpenSSL\nRUN apt-get update && apt-get install -y --no-install-recommends make perl && rm -rf /var/lib/apt/lists/*\n\n" if /^RUN \. \/env-cargo && \\$/ && !$done++' "$DIR/Dockerfile"
fi
echo "[INFO] docker buildx -t vaultwarden-deb $DIR --build-arg DB=$CARGO_FEATURES"
docker buildx build -t vaultwarden-deb "$SRC" --build-arg DB="$CARGO_FEATURES" --target dpkg -f "$DIR/Dockerfile"

CID=$(docker run -d vaultwarden-deb)
docker cp "$CID:/outdir/${PACKAGEDIR}.deb" "$DST/${PACKAGEDIR}-${OS_VERSION_NAME}-${REF}-${DB_TYPE}-${ARCH_DIR}.deb"
docker rm "$CID"
