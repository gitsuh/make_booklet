#!/usr/bin/env bash
# make_booklet.sh — Convert a PDF into a booklet-ready PDF for double-sided printing.
#
# SPDX-License-Identifier: MIT
# Full text in LICENSE or at https://opensource.org/licenses/MIT
#
# Lays out exactly 2 source pages per landscape sheet in saddle-stitch booklet
# page order, automatically padding with blank pages so the input page count
# is a multiple of 4 (the requirement for proper booklet imposition).
#
# USAGE
#   ./make_booklet.sh <input.pdf> <output.pdf> [options]
#
# OPTIONS
#   --paper <size>           a4 | letter | legal | a3 | b5 ...   (default: a4)
#   --margin <t> <r> <b> <l> Margins (e.g. 1cm 1cm 1cm 1cm). Either four
#                            separate tokens OR a single quoted string.
#                                                            (default: 1cm x 4)
#   --no-blanks              Skip padding when input has odd / non-mod-4 pages.
#                            Advanced flag — produces an imposition-misaligned
#                            booklet. Use only if you know what you are doing.
#   -h, --help               Show this help and exit.
#
# EXAMPLES
#   ./make_booklet.sh mybook.pdf booklet_out.pdf
#   ./make_booklet.sh in.pdf out.pdf --paper letter --margin 2cm 2cm 2cm 2cm
#   ./make_booklet.sh in.pdf out.pdf --no-blanks
#
# DEPENDENCIES
#   Primary  : pdfjam   (full booklet imposition: ordering + 2-up + landscape)
#   Fallback : pdftk    (page reordering only — see warning printed at runtime)
#              + ghostscript (gs) for blank-page generation in fallback mode
#   Optional : pdfinfo  (used to count pages when present; pdftk is used otherwise)
#
# INSTALL HINTS
#   Debian/Ubuntu : sudo apt install texlive-extra-utils ghostscript poppler-utils
#   RHEL/Fedora   : sudo dnf install texlive-pdfjam ghostscript poppler-utils
#   Arch Linux    : sudo pacman -S texlive-binextra ghostscript poppler
#   macOS Homebrew: brew install --cask mactex-no-gui   # provides pdfjam
#                   brew install ghostscript poppler
#
# NOTES
#   After generating the booklet PDF, print it DOUBLE-SIDED with the duplex
#   option set to "flip on SHORT edge". Stack the printed sheets, fold down
#   the middle, and the pages will be in correct reading order.
# =============================================================================

set -euo pipefail

# -----------------------------------------------------------------------------
# Configurable defaults — overridden by CLI flags below.
# -----------------------------------------------------------------------------
PAPER="a4"
MARGIN_TOP="1cm"
MARGIN_RIGHT="1cm"
MARGIN_BOTTOM="1cm"
MARGIN_LEFT="1cm"
NO_BLANKS=0
INPUT=""
OUTPUT=""
INPUT_WORK=""   # may be set to a padded temp file in fallback mode

# -----------------------------------------------------------------------------
# Tiny logging helpers — write to stderr so stdout stays clean for piping.
# -----------------------------------------------------------------------------
log_info()  { printf '[INFO]  %s\n' "$*" >&2; }
log_warn()  { printf '[WARN]  %s\n' "$*" >&2; }
log_error() { printf '[ERROR] %s\n' "$*" >&2; }
die()       { log_error "$*"; exit 1; }

# -----------------------------------------------------------------------------
# usage(): print help, then exit with the supplied status (default 1).
# -----------------------------------------------------------------------------
usage() {
    cat <<'EOF'
make_booklet.sh — Generate a booklet-ready PDF (2 pages per landscape sheet,
             page order computed for saddle-stitch binding).

USAGE
  make_booklet.sh <input.pdf> <output.pdf> [options]

OPTIONS
  --paper <size>            Paper size: a4, letter, legal, a3, b5, ...
                            (default: a4)
  --margin <t> <r> <b> <l>  Four margin values (each like 1cm or 0.5in), or a
                            single quoted string of four values.
                            (default: 1cm 1cm 1cm 1cm)
  --no-blanks               Do NOT pad with blank pages when the input page
                            count is not a multiple of 4. (Advanced.)
  -h, --help                Show this help and exit.

EXAMPLES
   mybook.pdf booklet_out.pdf
  make_booklet.sh in.pdf out.pdf --paper letter --margin 2cm 2cm 2cm 2cm
  make_booklet.sh in.pdf out.pdf --margin "1.5cm 1.5cm 1.5cm 1.5cm"
  make_booklet.sh in.pdf out.pdf --no-blanks

ENVIRONMENT
  BOOKLET_FORCE=1   Skip the overwrite confirmation prompt (for scripting).

NOTES
  Print the resulting PDF double-sided, flipping on the SHORT edge. Stack,
  fold down the middle, and read.
EOF
    exit "${1:-1}"
}

# -----------------------------------------------------------------------------
# print_install_hint(): printed when no usable backend tool is found.
# -----------------------------------------------------------------------------
print_install_hint() {
    cat <<'EOF' >&2

Required tool not found. Install pdfjam (recommended) or pdftk:

  Debian/Ubuntu : sudo apt update && sudo apt install texlive-extra-utils
                  # fallback: sudo apt install pdftk-java ghostscript
  RHEL/Fedora   : sudo dnf install texlive-pdfjam
                  # fallback: sudo dnf install pdftk ghostscript
  Arch Linux    : sudo pacman -S texlive-binextra
                  # fallback: sudo pacman -S pdftk ghostscript
  macOS (brew)  : brew install --cask mactex-no-gui      # provides pdfjam
                  # fallback: brew install pdftk-java ghostscript

EOF
}

# -----------------------------------------------------------------------------
# parse_args(): hand-rolled CLI parser.
#
# We do not use getopts because it lacks long-option support in portable
# Bourne-Again form. We do support both styles for --margin:
#     --margin "1cm 1cm 1cm 1cm"   (one quoted token containing spaces)
#     --margin 1cm 1cm 1cm 1cm     (four separate tokens)
# -----------------------------------------------------------------------------
parse_args() {
    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                usage 0
                ;;
            --paper)
                [[ $# -ge 2 ]] || die "--paper requires a value (e.g., a4, letter)"
                PAPER="$2"
                shift 2
                ;;
            --margin)
                shift  # consume the --margin token itself
                if [[ $# -ge 1 && "$1" == *" "* ]]; then
                    # Single quoted string form, e.g. --margin "1cm 1cm 1cm 1cm"
                    # shellcheck disable=SC2206
                    local parts=( $1 )
                    [[ ${#parts[@]} -eq 4 ]] || \
                        die '--margin string must contain exactly 4 values'
                    MARGIN_TOP="${parts[0]}"
                    MARGIN_RIGHT="${parts[1]}"
                    MARGIN_BOTTOM="${parts[2]}"
                    MARGIN_LEFT="${parts[3]}"
                    shift 1
                elif [[ $# -ge 4 ]]; then
                    # Four-token form, e.g. --margin 2cm 2cm 2cm 2cm
                    MARGIN_TOP="$1"
                    MARGIN_RIGHT="$2"
                    MARGIN_BOTTOM="$3"
                    MARGIN_LEFT="$4"
                    shift 4
                else
                    die '--margin requires 4 values: <top> <right> <bottom> <left>'
                fi
                ;;
            --no-blanks)
                NO_BLANKS=1
                shift
                ;;
            --)
                shift
                while [[ $# -gt 0 ]]; do positional+=("$1"); shift; done
                ;;
            -*)
                die "Unknown option: $1 (run with --help for usage)"
                ;;
            *)
                positional+=("$1")
                shift
                ;;
        esac
    done

    if [[ ${#positional[@]} -lt 2 ]]; then
        usage 1
    fi
    INPUT="${positional[0]}"
    OUTPUT="${positional[1]}"
    if [[ ${#positional[@]} -gt 2 ]]; then
        log_warn "Ignoring extra positional arguments: ${positional[*]:2}"
    fi
}

# -----------------------------------------------------------------------------
# validate_input(): existence, readability, .pdf extension (case-insensitive),
# and the "%PDF-" magic-byte sniff. We do NOT rely on `file(1)` because its
# database varies across distros and macOS.
# -----------------------------------------------------------------------------
validate_input() {
    [[ -e "$INPUT" ]] || die "Input file not found: $INPUT"
    [[ -f "$INPUT" ]] || die "Input is not a regular file: $INPUT"
    [[ -r "$INPUT" ]] || die "Input file is not readable: $INPUT"

    # Case-insensitive .pdf extension check, portable to bash 3.2 (macOS).
    case "$(printf '%s' "$INPUT" | tr '[:upper:]' '[:lower:]')" in
        *.pdf) : ;;
        *) die "Input file must end in .pdf: $INPUT" ;;
    esac

    # PDF magic bytes: every conforming PDF starts with "%PDF-".
    local magic=""
    magic="$(LC_ALL=C head -c 5 -- "$INPUT" 2>/dev/null || true)"
    [[ "$magic" == "%PDF-" ]] || \
        die "File does not appear to be a valid PDF (bad magic bytes): $INPUT"
}

# -----------------------------------------------------------------------------
# confirm_overwrite(): cp -i style overwrite prompt for the OUTPUT file.
# Honours BOOKLET_FORCE=1 in the environment for non-interactive use.
# -----------------------------------------------------------------------------
confirm_overwrite() {
    [[ -e "$OUTPUT" ]] || return 0

    if [[ "${BOOKLET_FORCE:-0}" == "1" ]]; then
        log_warn "Overwriting existing file (BOOKLET_FORCE=1): $OUTPUT"
        return 0
    fi
    if [[ ! -t 0 ]]; then
        die "Output exists ($OUTPUT) and stdin is not a TTY. Set BOOKLET_FORCE=1 to overwrite."
    fi
    printf 'Output file "%s" exists. Overwrite? [y/N] ' "$OUTPUT" >&2
    local reply=""
    read -r reply
    case "$reply" in
        y|Y|yes|YES|Yes) : ;;
        *) die "Aborted by user." ;;
    esac
}

# -----------------------------------------------------------------------------
# get_page_count(): emit the integer page count of $1.
# Tries `pdfinfo` first (fastest, most reliable), then `pdftk dump_data`,
# then a last-ditch grep over the raw PDF object catalog.
# -----------------------------------------------------------------------------
get_page_count() {
    local pdf="$1"
    local n=""
    if command -v pdfinfo >/dev/null 2>&1; then
        n="$(pdfinfo -- "$pdf" 2>/dev/null | awk -F: '/^Pages:/ {gsub(/ /,"",$2); print $2; exit}')"
    elif command -v pdftk >/dev/null 2>&1; then
        n="$(pdftk "$pdf" dump_data 2>/dev/null | awk '/^NumberOfPages:/ {print $2; exit}')"
    else
        # Heuristic: count "/Type /Page" objects (excluding "/Type /Pages").
        # Good enough as a last resort; both pdfjam and pdftk paths have a
        # better counter available to them, so this is rarely reached.
        n="$(LC_ALL=C grep -aoE '/Type[[:space:]]*/Page[^s]' "$pdf" 2>/dev/null | wc -l | tr -d ' ')"
    fi
    [[ "$n" =~ ^[0-9]+$ && "$n" -gt 0 ]] || die "Could not determine page count of $pdf"
    printf '%s\n' "$n"
}

# -----------------------------------------------------------------------------
# compute_booklet_order(): given a page count $1 (must be a multiple of 4),
# emit the 1-indexed page order required for saddle-stitch booklet imposition,
# as a comma-separated list.
#
# Walk two pointers inward from each end of the document:
#     i = 1, j = N
#     while i < j:
#         sheet front = [j, i]            # outer side, two pages side-by-side
#         sheet back  = [i+1, j-1]        # inner side, after duplex flip
#         i += 2 ; j -= 2
#
# For N=8 this yields:  8,1,2,7,6,3,4,5
#     Sheet 1 front: 8 1   Sheet 1 back: 2 7
#     Sheet 2 front: 6 3   Sheet 2 back: 4 5
#
# When the printer flips on the SHORT edge and the operator folds the stack
# down the middle, pages emerge in correct reading order 1, 2, 3, ..., N.
# -----------------------------------------------------------------------------
compute_booklet_order() {
    local n="$1"
    local i=1
    local j="$n"
    local order=""
    while (( i < j )); do
        order+=",$j,$i,$((i+1)),$((j-1))"
        i=$(( i + 2 ))
        j=$(( j - 2 ))
    done
    printf '%s\n' "${order#,}"   # strip the leading comma
}

# -----------------------------------------------------------------------------
# run_pdfjam(): primary path. pdfjam handles booklet ordering, blank-page
# padding, landscape rotation, and 2-up imposition all in one invocation.
# -----------------------------------------------------------------------------
run_pdfjam() {
    log_info "Backend: pdfjam"

    local pages
    pages="$(get_page_count "$INPUT")"
    log_info "Input has $pages page(s)."

    local pad=$(( (4 - pages % 4) % 4 ))
    if (( pad > 0 )); then
        if (( NO_BLANKS )); then
            log_warn "Input page count ($pages) is not a multiple of 4 and --no-blanks was given."
            log_warn "pdfjam's booklet mode pads internally regardless; this flag is honored only"
            log_warn "in the pdftk fallback path. Booklet output will still pad by $pad page(s)."
        else
            log_info "Will pad with $pad blank page(s) to reach a multiple of 4 (= $((pages+pad)))."
        fi
    fi

    # pdfjam options reference:
    #   --booklet true    Compute booklet page order automatically.
    #   --landscape       Force landscape sheet orientation.
    #   --nup '2x1'       Two source pages per sheet, side-by-side.
    #   --paper Xpaper    LaTeX-style paper key (a4paper, letterpaper, ...).
    #   --outfile         Explicit output path (overrides --suffix).
    #   --delta "X Y"     Gutter (gap) between adjacent nup tiles.
    #   --frame false     Do not draw a visible frame around tiles.
    #   --quiet           Suppress LaTeX chatter.
    #
    # Margin handling: pdfjam exposes inter-tile gutter (--delta) and overall
    # content offset (--offset) but does not expose true outer page margins
    # without a custom geometry preamble. We map the user's left margin to
    # the horizontal gutter and the top margin to the vertical gutter, which
    # gives a predictable, intuitive result for booklet output.
    local jam_args=(
        --booklet true
        --landscape
        --nup '2x1'
        --paper "${PAPER}paper"
        --frame false
        --delta "${MARGIN_LEFT} ${MARGIN_TOP}"
        --offset "0cm 0cm"
        --outfile "$OUTPUT"
        --quiet
    )

    # pdfjam returns non-zero on LaTeX failure; -e + the explicit `|| die`
    # ensures we surface a useful message instead of silently exiting.
    pdfjam "${jam_args[@]}" -- "$INPUT" \
        || die "pdfjam failed; see its log file (printed above or in \$TMPDIR)."
}

# -----------------------------------------------------------------------------
# run_pdftk_fallback(): used when pdfjam is not installed.
#
# IMPORTANT: pdftk alone CANNOT do 2-up landscape imposition. This fallback
# does only the page reordering and (optionally) blank padding. The user is
# warned, and they will need a separate impositioner (pdfnup, mutool poster,
# pdfbook2, etc.) to finish the layout — or they should install pdfjam.
# -----------------------------------------------------------------------------
run_pdftk_fallback() {
    log_warn "pdfjam not found; falling back to pdftk for page REORDERING ONLY."
    log_warn "pdftk cannot perform 2-up landscape imposition by itself."
    log_warn "The output will have pages in correct booklet ORDER but stay 1-up."
    log_warn "Install pdfjam (texlive-extra-utils / texlive-pdfjam) for full output."

    command -v pdftk >/dev/null 2>&1 || die "pdftk is required for the fallback path."

    local pages
    pages="$(get_page_count "$INPUT")"
    log_info "Input has $pages page(s)."

    # All temp files live in $tmp; the trap guarantees cleanup on exit.
    local tmp
    tmp="$(mktemp -d 2>/dev/null || mktemp -d -t booklet)"
    trap 'rm -rf -- "$tmp"' EXIT

    local target=$pages
    if (( pages % 4 != 0 )); then
        if (( NO_BLANKS )); then
            log_warn "--no-blanks given; not padding. Booklet imposition will be misaligned."
        else
            local pad=$(( (4 - pages % 4) % 4 ))
            target=$(( pages + pad ))
            log_info "Padding from $pages to $target pages with $pad blank page(s)."

            command -v gs >/dev/null 2>&1 || \
                die "ghostscript (gs) is required to generate blank pages in fallback mode. Install it, or rerun with --no-blanks."

            # Build a one-page blank PDF in the requested paper size. Map a few
            # common names to ghostscript's paper-size keywords; otherwise pass
            # through verbatim and trust the user's choice.
            local paper_lc
            paper_lc="$(printf '%s' "$PAPER" | tr '[:upper:]' '[:lower:]')"
            local gs_paper
            case "$paper_lc" in
                a3|a4|a5|b4|b5|letter|legal|ledger|tabloid|executive)
                    gs_paper="$paper_lc" ;;
                *)
                    gs_paper="$paper_lc" ;;
            esac
            local blank="$tmp/blank.pdf"
            gs -q -sDEVICE=pdfwrite -dNOPAUSE -dBATCH \
               "-sPAPERSIZE=${gs_paper}" -o "$blank" -c showpage \
                || die "ghostscript failed to generate a blank page."

            # Concatenate input + N copies of blank into a padded working file.
            local seq="A1-end"
            local k
            for ((k=0; k<pad; k++)); do seq+=" B1"; done
            # shellcheck disable=SC2086
            pdftk A="$INPUT" B="$blank" cat $seq output "$tmp/padded.pdf" \
                || die "pdftk failed while padding blank pages."
            INPUT_WORK="$tmp/padded.pdf"
        fi
    fi
    INPUT_WORK="${INPUT_WORK:-$INPUT}"

    # Compute the saddle-stitch order and pass it to `pdftk cat`.
    local order seq
    order="$(compute_booklet_order "$target")"
    seq="${order//,/ }"
    log_info "Booklet page order: $seq"

    # shellcheck disable=SC2086  # intentional word-splitting of $seq
    pdftk A="$INPUT_WORK" cat $seq output "$OUTPUT" \
        || die "pdftk failed while reordering pages."
}

# -----------------------------------------------------------------------------
# main(): orchestrate the steps. Order matters — validate before clobbering.
# -----------------------------------------------------------------------------
main() {
    if [[ $# -eq 0 ]]; then
        usage 1
    fi

    parse_args "$@"
    validate_input
    confirm_overwrite

    if command -v pdfjam >/dev/null 2>&1; then
        run_pdfjam
    elif command -v pdftk >/dev/null 2>&1; then
        run_pdftk_fallback
    else
        log_error "Neither 'pdfjam' nor 'pdftk' is installed."
        print_install_hint
        exit 127
    fi

    [[ -s "$OUTPUT" ]] || die "Output file was not produced or is empty: $OUTPUT"

    log_info "Booklet PDF written to: $OUTPUT"
    cat <<EOF

   Conversion completed
   Output : $OUTPUT
   Paper  : $PAPER
   Margin : ${MARGIN_TOP} ${MARGIN_RIGHT} ${MARGIN_BOTTOM} ${MARGIN_LEFT}

Note: Print this PDF double-sided (flip on short edge) to create a physical booklet.
EOF
}

main "$@"
