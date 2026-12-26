# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
# In `selfHostImage`: configure and build a C++ program of 48 files with CMake and `ninja -j16`.
# Every compiler is a fork() and an exec of a program in the image. Prints PASS.
set -euo pipefail

src=/tmp/src
mkdir -p "$src"
cat > "$src/CMakeLists.txt" <<'EOF'
cmake_minimum_required(VERSION 3.16)
project(selfhost LANGUAGES C CXX)
set(CMAKE_CXX_STANDARD 20)
file(GLOB units "${CMAKE_SOURCE_DIR}/unit*.cc")
add_library(units STATIC ${units})
add_executable(selfhost main.cc)
target_link_libraries(selfhost PRIVATE units)
EOF
declarations= calls=
for i in $(seq 48); do
  cat > "$src/unit$i.cc" <<EOF
#include <algorithm>
#include <map>
#include <regex>
#include <stdexcept>
#include <string>
int unit$i(const std::string &text) {
  static const std::regex word("[a-z]+$i?");
  std::map<std::string, int> count;
  for (std::sregex_iterator it(text.begin(), text.end(), word), end; it != end; ++it)
    count[it->str()]++;
  if (count.empty()) throw std::runtime_error("unit$i");
  return std::max_element(count.begin(), count.end(),
    [](const auto &a, const auto &b) { return a.second < b.second; })->second;
}
EOF
  declarations+="int unit$i(const std::string &);"$'\n'
  calls+=" + unit$i(argv[0])"
done
printf '#include <string>\n%sint main(int, char **argv) { return 0%s; }\n' \
  "$declarations" "$calls" > "$src/main.cc"

cmake -S "$src" -B /tmp/b -G Ninja -DCMAKE_BUILD_TYPE=Release
ninja -C /tmp/b -j16
# A second build finds nothing to do: times and the log of the first are right.
ninja -C /tmp/b -j16 | grep 'no work to do'
[ "$(head -c 4 /tmp/b/selfhost | od -An -c | tr -d ' ')" = '\0asm' ]
echo PASS
