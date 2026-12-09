#!/bin/sh
# Re-fetch the upstream RISC-V ABI documents used by this directory.
# Run from refs/abi-docs (or anywhere; the script cd's to its own directory).
#
#   ./fetch.sh                    # default: RISC-V psABI v2.0-rc1
#   PSABI_REF=v2.0-rc2 ./fetch.sh # another psABI tag/branch
#   USE_PROXYCHAINS=0 ./fetch.sh  # do not wrap curl with proxychains4
#
# The script is intentionally architecture-specific: this directory is about
# RISC-V, not x86-64 System V.
set -eu

cd "$(dirname "$0")"
mkdir -p psabi src web

PSABI_REF=${PSABI_REF:-v2.0-rc1}
PSABI_REPO=${PSABI_REPO:-https://raw.githubusercontent.com/riscv-non-isa/riscv-elf-psabi-doc}
PSABI_HTML_URL=${PSABI_HTML_URL:-https://riscv-non-isa.github.io/riscv-elf-psabi-doc/}
PSABI_PDF_URL=${PSABI_PDF_URL:-https://github.com/riscv-non-isa/riscv-elf-psabi-doc/releases/download/${PSABI_REF}/riscv-abi.pdf}
GCC_REPO=${GCC_REPO:-https://raw.githubusercontent.com/gcc-mirror/gcc/master}
LLVM_REPO=${LLVM_REPO:-https://raw.githubusercontent.com/llvm/llvm-project/main}

CURL=${CURL:-curl}
case "${USE_PROXYCHAINS:-auto}" in
  0|no|false) : ;;
  1|yes|true)
    if ! command -v proxychains4 >/dev/null 2>&1; then
      echo "USE_PROXYCHAINS=1 but proxychains4 is not installed" >&2
      exit 1
    fi
    CURL="proxychains4 -q $CURL"
    ;;
  *)
    if command -v proxychains4 >/dev/null 2>&1; then
      CURL="proxychains4 -q $CURL"
    fi
    ;;
esac

fetch() { # url out
  $CURL -sSL --retry 5 --retry-delay 2 "$1" -o "$2"
}

html2txt() { # html txt
  if command -v elinks >/dev/null 2>&1; then
    elinks -dump -no-numbering -no-references "$1" > "$2"
  elif command -v lynx >/dev/null 2>&1; then
    lynx -dump -nolist "$1" > "$2"
  elif command -v pandoc >/dev/null 2>&1; then
    pandoc -f html -t plain "$1" -o "$2"
  else
    python3 - "$1" "$2" <<'PY'
import html
import re
import sys

src, out = sys.argv[1], sys.argv[2]
s = open(src, encoding="utf-8", errors="replace").read()
s = re.sub(r"(?is)<(script|style).*?</\1>", "", s)
s = re.sub(r"(?is)<br\s*/?>", "\n", s)
s = re.sub(r"(?is)</(p|div|li|tr|h[1-6]|pre|dt|dd)>", "\n", s)
s = re.sub(r"(?s)<[^>]+>", " ", s)
s = html.unescape(s)
s = re.sub(r"[ \t]+", " ", s)
s = re.sub(r"\n\s*\n+", "\n\n", s)
open(out, "w", encoding="utf-8").write(s)
PY
  fi
}

# ---------------------------------------------------------------------------
# RISC-V psABI (authoritative)
# ---------------------------------------------------------------------------
for f in README.md policy.md preamble.adoc prelude.adoc introduction.adoc \
         riscv-abi.adoc riscv-cc.adoc riscv-elf.adoc riscv-dwarf.adoc \
         riscv-rtabi.adoc riscv-atomic.adoc vector_type_infos.adoc \
         Makefile LICENSE; do
  out="psabi/$f"
  case "$f" in
    README.md) out="psabi/UPSTREAM-README.md" ;;
  esac
  echo "psabi: $f"
  fetch "$PSABI_REPO/$PSABI_REF/$f" "$out"
done

echo "psabi: riscv-abi.pdf"
fetch "$PSABI_PDF_URL" riscv-abi.pdf

echo "psabi: rendered HTML + text"
fetch "$PSABI_HTML_URL" riscv-abi.html
html2txt riscv-abi.html riscv-abi.txt

# ---------------------------------------------------------------------------
# GCC: RISC-V options and backend sources
# ---------------------------------------------------------------------------
for p in RISC-V-Options; do
  echo "gcc: $p"
  fetch "https://gcc.gnu.org/onlinedocs/gcc/$p.html" "web/gcc-$p.html"
  html2txt "web/gcc-$p.html" "web/gcc-$p.txt"
done

for f in riscv.h riscv.cc; do
  echo "gcc: config/riscv/$f"
  fetch "$GCC_REPO/gcc/config/riscv/$f" "src/gcc-$f"
done

# ---------------------------------------------------------------------------
# LLVM: RISC-V calling convention / frame lowering / registers
# ---------------------------------------------------------------------------
for f in RISCVCallingConv.td RISCVCallingConv.h RISCVCallingConv.cpp \
         RISCVRegisterInfo.td RISCVFrameLowering.cpp \
         RISCVISelLowering.cpp RISCVISelLowering.h; do
  echo "llvm: $f"
  fetch "$LLVM_REPO/llvm/lib/Target/RISCV/$f" "src/llvm-$f"
done

echo "llvm: CallingConv.h"
fetch "$LLVM_REPO/llvm/include/llvm/IR/CallingConv.h" "src/llvm-CallingConv.h"
echo "llvm: CallingConvLower.h"
fetch "$LLVM_REPO/llvm/include/llvm/CodeGen/CallingConvLower.h" "src/llvm-CallingConvLower.h"

# ---------------------------------------------------------------------------
# Generic GCC internals: ABI/frame/argument/exception/varargs mechanisms
# ---------------------------------------------------------------------------
for p in Frame-Layout Exception-Handling Stack-Checking Frame-Registers \
         Elimination Stack-Arguments Register-Arguments Scalar-Return \
         Aggregate-Return Caller-Saves Function-Entry Tail-Calls \
         Stack-Smashing-Protection Varargs; do
  echo "gccint: $p"
  fetch "https://gcc.gnu.org/onlinedocs/gccint/$p.html" "web/gccint-$p.html"
  html2txt "web/gccint-$p.html" "web/gccint-$p.txt"
done

for p in Optimize-Options Code-Gen-Options; do
  echo "gcc: $p"
  fetch "https://gcc.gnu.org/onlinedocs/gcc/$p.html" "web/gcc-$p.html"
  html2txt "web/gcc-$p.html" "web/gcc-$p.txt"
done

# ---------------------------------------------------------------------------
# LLVM docs (target-independent mechanisms)
# ---------------------------------------------------------------------------
for p in LangRef CodeGenerator Statepoints GarbageCollection StackMaps \
         ExceptionHandling WritingAnLLVMBackend; do
  echo "llvm doc: $p"
  fetch "https://llvm.org/docs/$p.html" "web/llvm-$p.html"
  html2txt "web/llvm-$p.html" "web/llvm-$p.txt"
done

echo "llvm doc: GlobalISel/IRTranslator"
fetch "https://llvm.org/docs/GlobalISel/IRTranslator.html" "web/llvm-IRTranslator.html"
html2txt "web/llvm-IRTranslator.html" "web/llvm-IRTranslator.txt"

# ---------------------------------------------------------------------------
# Itanium C++ ABI (RISC-V C++ ABI is based on it)
# ---------------------------------------------------------------------------
echo "itanium: abi"
fetch "https://itanium-cxx-abi.github.io/cxx-abi/abi.html" "web/itanium-cxx-abi.html"
html2txt "web/itanium-cxx-abi.html" "web/itanium-cxx-abi.txt"

echo "itanium: abi-eh"
fetch "https://itanium-cxx-abi.github.io/cxx-abi/abi-eh.html" "web/itanium-cxx-abi-eh.html"
html2txt "web/itanium-cxx-abi-eh.html" "web/itanium-cxx-abi-eh.txt"

echo "done"
