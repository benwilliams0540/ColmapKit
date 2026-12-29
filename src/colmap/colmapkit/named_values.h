// SPDX-License-Identifier: BSD-3-Clause

#pragma once

#include <cstddef>
#include <filesystem>
#include <map>
#include <string>
#include <vector>

namespace colmap {
namespace internal {

// Reads lines of the form "NAME VALUE1 ... VALUEn" with exactly `num_values`
// finite numbers. The name is everything before the numbers, so it can contain
// spaces. Skips blank lines and lines starting with "#".
//
// Throws std::invalid_argument, naming `description` and the line, if a line
// has another form or repeats a name.
std::map<std::string, std::vector<double>> ReadNamedValues(
    const std::filesystem::path& path,
    size_t num_values,
    const std::string& description);

}  // namespace internal
}  // namespace colmap
