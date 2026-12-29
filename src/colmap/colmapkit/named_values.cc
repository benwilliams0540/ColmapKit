// SPDX-License-Identifier: BSD-3-Clause

#include "colmap/colmapkit/named_values.h"

#include "colmap/util/string.h"

#include <cmath>
#include <fstream>
#include <locale>
#include <optional>
#include <sstream>
#include <stdexcept>
#include <utility>

namespace colmap {
namespace internal {
namespace {

std::optional<double> ParseFiniteDouble(const std::string& text) {
  std::istringstream stream(text);
  // The files use a decimal point in every locale.
  stream.imbue(std::locale::classic());
  double value = 0;
  stream >> value;
  if (stream.fail() || !stream.eof() || !std::isfinite(value)) {
    return std::nullopt;
  }
  return value;
}

}  // namespace

std::map<std::string, std::vector<double>> ReadNamedValues(
    const std::filesystem::path& path,
    const size_t num_values,
    const std::string& description) {
  std::ifstream file(path);
  if (!file) {
    throw std::invalid_argument("Could not open the " + description + " file.");
  }

  std::map<std::string, std::vector<double>> values_by_name;
  std::string line;
  size_t line_number = 0;
  while (std::getline(file, line)) {
    ++line_number;
    StringTrim(&line);
    if (line.empty() || line[0] == '#') {
      continue;
    }
    const auto fail = [&](const std::string& reason) {
      throw std::invalid_argument("Invalid " + description + " file, line " +
                                  std::to_string(line_number) + ": " + reason);
    };

    std::vector<double> values(num_values);
    for (size_t i = num_values; i > 0; --i) {
      const size_t separator = line.find_last_of(" \t");
      if (separator == std::string::npos) {
        fail("expected a name and " + std::to_string(num_values) + " numbers.");
      }
      const std::optional<double> value =
          ParseFiniteDouble(line.substr(separator + 1));
      if (!value.has_value()) {
        fail("expected a name and " + std::to_string(num_values) + " numbers.");
      }
      values[i - 1] = *value;
      line.resize(separator);
      StringTrim(&line);
    }
    if (line.empty()) {
      fail("the name is missing.");
    }
    if (!values_by_name.emplace(line, std::move(values)).second) {
      fail("\"" + line + "\" is listed twice.");
    }
  }
  return values_by_name;
}

}  // namespace internal
}  // namespace colmap
