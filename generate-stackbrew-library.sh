#!/usr/bin/env bash
set -Eeuo pipefail

# ----- config -----
SOURCE_REPO="https://github.com/DDVTECH/mistserver.git"
DOCKER_REPO="https://github.com/DDVTECH/mistserver-docker-builder.git"
FILE="Dockerfile.mistserver"
ARCHES="amd64 arm64v8"
MIN_VERSION="3.11"
MAX_VERSIONS=10
ALPINE_VERSION="3.24"
MBEDTLS_VERSION="3.6.6"
MBEDTLS_SHA256="8fb65fae8dcae5840f793c0a334860a411f884cc537ea290ce1c52bb64ca007a"

# ----- collect numeric tags -----
mapfile -t versions_all < <(
	git ls-remote --tags --refs "$SOURCE_REPO" \
	| awk '{print $2}' \
	| sed 's#refs/tags/##' \
	| grep -E '^[0-9]+\.[0-9]+(\.[0-9]+)?$' \
	| sort -Vr
)

# ----- shallow clone for file checks + extraction -----
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

git clone --quiet --filter=blob:none --no-checkout "$SOURCE_REPO" "$TMP"

# ----- version compare -----
ver_ge() {
	local a b IFS=.
	read -r -a a <<<"$1"
	read -r -a b <<<"$2"
	for i in 0 1 2; do
		if (( ${a[i]:-0} > ${b[i]:-0} )); then return 0; fi
		if (( ${a[i]:-0} < ${b[i]:-0} )); then return 1; fi
	done
	return 0
}

# ----- release tarball checksum (fails if the tarball is not published) -----
mist_sha256() {
	curl -fsSL "https://r.mistserver.org/dl/mistserver_sourceV$1.tar.gz" 2>/dev/null \
	| sha256sum | awk '{print $1}'
}

# ----- filter valid versions -----
versions=()
declare -A checksums
declare -A minorTaken
skipped=0

for v in "${versions_all[@]}"; do
	if ver_ge "$v" "$MIN_VERSION" \
	&& git -C "$TMP" cat-file -e "refs/tags/$v:$FILE" 2>/dev/null; then
		minor="${v%.*}"
		[[ "$v" == *.*.* ]] || minor="$v"
		if [[ -n "${minorTaken[$minor]:-}" ]]; then
			echo "NOTE: skipping $v, superseded by a newer $minor release" >&2
			skipped=1
			continue
		fi
		if ! sha="$(mist_sha256 "$v")"; then
			echo "WARNING: skipping $v, no release tarball on r.mistserver.org" >&2
			skipped=1
			continue
		fi
		versions+=( "$v" )
		checksums[$v]="$sha"
		minorTaken[$minor]=1
	fi
	(( ${#versions[@]} >= MAX_VERSIONS )) && break
done

# ----- logging -----
if (( skipped )); then
	echo >&2
fi
if ((${#versions[@]} == 0)); then
	echo "ERROR: no tags >= $MIN_VERSION with Dockerfile found" >&2
	exit 1
fi

latest="${versions[0]}"

# ----- resolve commits -----
declare -A versionCommits
for v in "${versions[@]}"; do
	versionCommits[$v]="$(
		git ls-remote --tags --refs "$SOURCE_REPO" "refs/tags/$v" | awk '{print $1}'
	)"
done

# ----- generate dockerfiles into version folders -----
render_dockerfile() {
	sed \
		-e "s|@ALPINE_VERSION@|$ALPINE_VERSION|g" \
		-e "s|@MIST_VERSION@|$1|g" \
		-e "s|@MIST_SHA256@|$2|g" \
		-e "s|@MBEDTLS_VERSION@|$MBEDTLS_VERSION|g" \
		-e "s|@MBEDTLS_SHA256@|$MBEDTLS_SHA256|g" \
	<<'EOF'
FROM alpine:@ALPINE_VERSION@

ARG MIST_OPTS=""
ARG MIST_DEBUG=3
ENV MIST_VERSION=@MIST_VERSION@
ENV MIST_SHA256=@MIST_SHA256@

ENV MBEDTLS_VERSION=@MBEDTLS_VERSION@
ENV MBEDTLS_SHA256=@MBEDTLS_SHA256@

RUN set -eux; \
  apk add --no-cache --virtual .build-deps \
    git \
    patch \
    meson \
    ninja \
    gcc \
    g++ \
    linux-headers \
    pigz \
    curl \
    cjson-dev \
    pkgconfig \
    pax-utils; \
  \
  curl -fsSL -o /tmp/src.tar.gz "https://r.mistserver.org/dl/mistserver_sourceV${MIST_VERSION}.tar.gz"; \
  echo "${MIST_SHA256} */tmp/src.tar.gz" | sha256sum -c -; \
  mkdir /src; \
  tar -xzf /tmp/src.tar.gz -C /src; \
  rm -f /tmp/src.tar.gz; \
  \
# Explicitly build mbedtls because official builds lack DTLS-SRTP support required for WebRTC
  mkdir -p /deps/build/mbedtls; \
  curl -fsSL -o /tmp/mbedtls-${MBEDTLS_VERSION}.tar.bz2 "https://github.com/Mbed-TLS/mbedtls/releases/download/mbedtls-${MBEDTLS_VERSION}/mbedtls-${MBEDTLS_VERSION}.tar.bz2"; \
  echo "${MBEDTLS_SHA256} */tmp/mbedtls-${MBEDTLS_VERSION}.tar.bz2" | sha256sum -c -; \
  tar -xjf /tmp/mbedtls-${MBEDTLS_VERSION}.tar.bz2 -C /deps; \
  rm -f /tmp/mbedtls-${MBEDTLS_VERSION}.tar.bz2; \
  \
  cp /src/subprojects/packagefiles/mbedtls/meson.build /deps/mbedtls-${MBEDTLS_VERSION}/; \
  cp /src/subprojects/packagefiles/mbedtls/include/mbedtls/mbedtls_config.h /deps/mbedtls-${MBEDTLS_VERSION}/include/mbedtls/; \
  \
  cd /deps/build/mbedtls; \
  meson setup /deps/mbedtls-${MBEDTLS_VERSION} -Dstrip=true; \
  meson install; \
  \
  mkdir /build; \
  cd /build; \
  meson setup /src \
    -DDOCKERRUN=true \
    -DNOUPDATE=true \
    -DDEBUG=${MIST_DEBUG} \
    -DVERSION=${MIST_VERSION} \
    -DRELEASE="Docker_$(apk --print-arch)" \
    -Dstrip=true \
    ${MIST_OPTS:-}; \
  ninja install; \
  \
  runDeps="$( \
    scanelf --needed --nobanner --format '%n' --recursive /usr/local \
      | tr ',' '\n' \
      | sort -u \
      | awk 'system("[ -e /usr/local/lib/" $1 " ]") == 0 { next } { print "so:" $1 }' \
  )"; \
  apk add --no-cache --virtual .mist-rundeps $runDeps; \
  apk del --no-network .build-deps; \
  rm -rf /src /deps /build; \
  \
  MistController --version

# Default: WebUI/API 4242
# Protocol-specific: HTTP 8080, RTMP 1935, RTSP 5554, SRT 8889/udp, WebRTC 18203/udp
EXPOSE 4242

ENTRYPOINT ["MistController"]
EOF
}

for v in "${versions[@]}"; do
	IFS=. read -r major minor _ <<<"$v"
	dir="$major.$minor"
	mkdir -p "$dir"
	render_dockerfile "$v" "${checksums[$v]}" > "$dir/$FILE"
done

# ----- get the latest commit -----
DOCKER_COMMIT="$(
	git ls-remote "$DOCKER_REPO" refs/heads/main | awk '{print $1}'
)"

# ----- manifest header -----
cat <<-HEADER
Maintainers: Jaron Viëtor <jaron.vietor@ddvtech.com> (@Thulinma),
             Marco van Dijk <marco.van.dijk@ddvtech.com> (@stronk-dev),
             Carina van der Meer <carina.van.der.meer@ddvtech.com> (@thoronwen),
             Balder Viëtor <balder.vietor@ddvtech.com> (@Rokamun),
             Ramkoemar Bhoera <ramkoemar.bhoera@ddvtech.com> (@ramkoemar),
             Juno Jense <unit-stamp-sled@duck.com> (@junojense)
GitRepo: $DOCKER_REPO
GitFetch: refs/heads/main
GitCommit: $DOCKER_COMMIT
HEADER

# ----- image entries -----
declare -A majorAliased
for v in "${versions[@]}"; do
	IFS=. read -r major minor _ <<<"$v"

	aliases=( "$v" )
	if [[ "$v" != "$major.$minor" ]]; then
		aliases+=( "$major.$minor" )
	fi
	if [[ -z "${majorAliased[$major]:-}" ]]; then
		majorAliased[$major]=1
		aliases+=( "$major" )
	fi

	tagList=( "${aliases[@]}" "${aliases[@]/%/-alpine$ALPINE_VERSION}" )
	if [[ "$v" == "$latest" ]]; then
		tagList+=( latest )
	fi
	tags="$(printf '%s, ' "${tagList[@]}")"
	tags="${tags%, }"

	cat <<-METADATA

Tags: $tags
Architectures: ${ARCHES// /, }
Directory: $major.$minor
File: $FILE

METADATA
done
