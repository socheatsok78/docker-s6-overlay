#!/usr/bin/env bash
#
# Requirements:
#   - bash 4.0+ (associative arrays, local -A)
#   - gh 2.0+ (gh api with --jq)
#   - curl 7.73+ (--retry-all-errors needs 7.71+, --output-dir needs 7.73+)
#   - awk (any POSIX awk)
#   - coreutils (mktemp, mkdir, rm, env, basename, dirname)
#
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
template_dir="${script_dir}/templates"
script_name="$(basename "${0}")"
outdir='library'
overwrite='false'
tmp_dir=''

cleanup() {
	if [[ -n ${tmp_dir} ]]; then
		rm -rf "${tmp_dir}"
	fi
}

trap 'cleanup' EXIT

GITHUB_REPOSITORY_OWNER="${GITHUB_REPOSITORY_OWNER:-socheatsok78}"
GITHUB_REPOSITORY="${GITHUB_REPOSITORY:-${GITHUB_REPOSITORY_OWNER}/docker-s6-overlay}"
S6_GITHUB_REPOSITORY='just-containers/s6-overlay'
S6_RELEASE_URL="https://github.com/${S6_GITHUB_REPOSITORY}/releases/download"

docker_platforms=('386' 'amd64' 'armv6' 'armv7' 'arm64' 'riscv64' 's390x')
symlink_archives=('noarch' 'arch')
bake_targets=('s6-overlay' 's6-overlay-symlinks' 's6-overlay-syslogd')

declare -A S6_ARCHIVE=(
	['386']='i686'
	['amd64']='x86_64'
	['arm64']='aarch64'
	['armv6']='armhf'
	['armv7']='arm'
	['riscv64']='riscv64'
	['s390x']='s390x'
)

declare -A BUILD_PLATFORM=(
	['386']='linux/386'
	['amd64']='linux/amd64'
	['armv6']='linux/arm/v6'
	['armv7']='linux/arm/v7'
	['arm64']='linux/arm64'
	['riscv64']='linux/riscv64'
	['s390x']='linux/s390x'
)

# Maps archive basename (with .tar.xz) to its sha256, filled per release.
declare -A checksums=()
declare -a required_archives=()

log() {
	printf '%s: %s\n' "${1}" "${2}"
}

# render <template> NAME=value ...
# Replaces {{NAME}} for each NAME passed. Markers for any other name are left
# unchanged, so check_markers can detect them. Values are read via ENVIRON,
# so they can contain newlines, '&' or backslashes.
render() {
	local template="${1}"
	local -a names=()
	local pair
	shift
	for pair in "${@}"; do
		names+=("${pair%%=*}")
	done
	env "${@}" awk -v names="${names[*]}" '
		BEGIN {
			count = split(names, list, " ")
			for (i = 1; i <= count; i++) {
				known[list[i]] = ENVIRON[list[i]]
			}
		}
		{
			line = $0
			out = ""
			while (match(line, /\{\{[A-Z_]+\}\}/)) {
				name = substr(line, RSTART + 2, RLENGTH - 4)
				out = out substr(line, 1, RSTART - 1)
				if (name in known) {
					out = out known[name]
				} else {
					out = out substr(line, RSTART, RLENGTH)
				}
				line = substr(line, RSTART + RLENGTH)
			}
			print out line
		}
	' "${template_dir}/${template}"
}

# check_markers <file> ...
# Prints each line that still contains a {{NAME}} marker and returns 1 if any are found.
check_markers() {
	awk '
		/\{\{[A-Z_]+\}\}/ {
			print FILENAME ": line " FNR ": unreplaced marker: " $0 | "cat 1>&2"
			found = 1
		}
		END { exit found }
	' "${@}"
}

releases() {
	gh api "repos/${S6_GITHUB_REPOSITORY}/releases" --jq '.[].tag_name' </dev/null
}

releases_filter() {
	awk -v pattern='v3.2' 'index($0, pattern) { print }'
}

s6_archive() {
	printf '%s\n' "${S6_ARCHIVE[${1}]}"
}

build_platform() {
	printf '%s\n' "${BUILD_PLATFORM[${1}]}"
}

platform_list() {
	local arch
	for arch in "${docker_platforms[@]}"; do
		printf '    "%s",\n' "$(build_platform "${arch}")"
	done
}

set_required_archives() {
	local arch
	required_archives=(
		's6-overlay-noarch.tar.xz'
		's6-overlay-symlinks-noarch.tar.xz'
		's6-overlay-symlinks-arch.tar.xz'
		'syslogd-overlay-noarch.tar.xz'
	)
	for arch in "${docker_platforms[@]}"; do
		required_archives+=("s6-overlay-$(s6_archive "${arch}").tar.xz")
	done
}

# load_checksums <version>
# Fills 'checksums' for every required archive of one release.
# Uses the digest GitHub reports on each asset when present. Otherwise it
# downloads the matching .sha256 assets in a single curl call.
# Returns 1 if any checksum cannot be obtained, so the caller can skip the release.
load_checksums() {
	local version="${1}" name digest archive sha_file
	local -A assets=()
	local -a missing=() urls=()

	checksums=()
	set_required_archives

	while IFS=$'\t' read -r name digest; do
		assets["${name}"]='1'
		if [[ ${name} == *.tar.xz && -n ${digest} ]]; then
			checksums["${name}"]="${digest#sha256:}"
		fi
	done < <(gh api "repos/${S6_GITHUB_REPOSITORY}/releases/tags/${version}" \
		--jq '.assets[] | [.name, (.digest // "")] | @tsv' </dev/null)

	for archive in "${required_archives[@]}"; do
		if [[ -n ${checksums[${archive}]:-} ]]; then
			continue
		fi
		if [[ -z ${assets[${archive}.sha256]:-} ]]; then
			log 'WARN' "No digest or .sha256 asset published for ${archive} in ${version}."
			return 1
		fi
		missing+=("${archive}")
		urls+=("${S6_RELEASE_URL}/${version}/${archive}.sha256")
	done

	if (( ${#missing[@]} == 0 )); then
		return 0
	fi

	rm -rf "${tmp_dir:?}/"*
	if ! curl \
		--fail \
		--silent \
		--show-error \
		--location \
		--retry 5 \
		--retry-delay 2 \
		--retry-all-errors \
		--remote-name-all \
		--output-dir "${tmp_dir}" \
		"${urls[@]}" </dev/null; then
		log 'WARN' "One or more checksum downloads failed for ${version}."
	fi

	for archive in "${missing[@]}"; do
		sha_file="${tmp_dir}/${archive}.sha256"
		if [[ ! -s ${sha_file} ]]; then
			log 'WARN' "Checksum download failed for ${archive} in ${version}."
			return 1
		fi
		checksums["${archive}"]="$(awk '{ print $1; exit }' "${sha_file}")"
	done

	return 0
}

# add_line <version> <archive-basename>
# Emits an ADD instruction for <archive-basename>.tar.xz with its sha256.
add_line() {
	local version="${1}" name="${2}"
	local archive="${name}.tar.xz"

	render add.tmpl \
		CHECKSUM="${checksums[${archive}]}" \
		URL="${S6_RELEASE_URL}/${version}/${archive}"
}

generate_bakefile() {
	local version="${1}" platforms targets='' target

	platforms="$(platform_list)"
	for target in "${bake_targets[@]}"; do
        if [[ -n "${targets}" ]]; then
            targets+=$'\n\n'
        fi
		targets+="$(render target.hcl.tmpl \
			TARGET="${target}" \
			TAG_SUFFIX="${target#s6-overlay}" \
			VERSION="${version}" \
			PLATFORMS="${platforms}")"
	done

	render docker-bake.hcl.tmpl SCRIPT_NAME="${script_name}" TARGETS="${targets}"
}

generate_dockerfile() {
	local version="${1}" noarch_add arch arch_stages='' stage_add
	local symlink_adds='' archive syslogd_add

	noarch_add="$(add_line "${version}" 's6-overlay-noarch')"

	for arch in "${docker_platforms[@]}"; do
		stage_add="$(add_line "${version}" "s6-overlay-$(s6_archive "${arch}")")"
        if [[ -n "${arch_stages}" ]]; then
            arch_stages+=$'\n\n'
        fi
		arch_stages+="$(render stage.tmpl ARCH="${arch}" ADD="${stage_add}")"
	done

	for archive in "${symlink_archives[@]}"; do
        if [[ -n "${symlink_adds}" ]]; then
            symlink_adds+=$'\n'
        fi
		symlink_adds+="$(add_line "${version}" "s6-overlay-symlinks-${archive}")"
	done

	syslogd_add="$(add_line "${version}" 'syslogd-overlay-noarch')"

	render Dockerfile.tmpl \
		SCRIPT_NAME="${script_name}" \
		NOARCH_ADD="${noarch_add}" \
		ARCH_STAGES="${arch_stages}" \
		SYMLINK_ADDS="${symlink_adds}" \
		SYSLOGD_ADD="${syslogd_add}"
}

main() {
	while [[ ${#} -gt 0 ]]; do
		case "${1}" in
			--outdir)
				outdir="${2}"
				shift 2
				;;
			--overwrite)
				overwrite='true'
				log 'INFO' 'Overwrite mode enabled, existing versions will be overwritten.'
				shift
				;;
			*)
				printf 'Usage: %s [--overwrite] [--outdir <output directory>]\n' "${0}" >&2
				exit 1
				;;
		esac
	done

	tmp_dir="$(mktemp -d)"

	releases | releases_filter | while read -r version; do
		if [[ -z ${version} ]]; then
			log 'WARN' 'Skipping an empty release tag.'
			continue
		fi

		local dir="${outdir}/${version}"
		local bakefile="${dir}/docker-bake.hcl"
		local dockerfile="${dir}/Dockerfile"

		if [[ ${overwrite} == 'true' ]]; then
			rm -rf "${dir:?}"
		fi

		if [[ -d ${dir} ]]; then
			log 'WARN' "Skipping version ${version} because it already exists."
			continue
		fi

		log 'INFO' "Loading checksums for release ${version}..."
		if ! load_checksums "${version}"; then
			log 'WARN' "Skipping release ${version}: checksums are unavailable."
			continue
		fi

		log 'INFO' "Generating files for release ${version}..."
		mkdir -p "${dir}"
		generate_bakefile "${version}" > "${bakefile}"
		generate_dockerfile "${version}" > "${dockerfile}"

		if ! check_markers "${bakefile}" "${dockerfile}"; then
			log 'WARN' "Unreplaced markers found for ${version}; removing its output."
			rm -rf "${dir:?}"
			continue
		fi
	done
}

main "${@}"
