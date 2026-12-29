// SPDX-License-Identifier: BSD-3-Clause

#include "colmap/colmapkit/named_values.h"

#include "colmap/util/testing.h"

#include <fstream>
#include <stdexcept>
#include <string>
#include <vector>

#include <gtest/gtest.h>

namespace colmap {
namespace internal {
namespace {

std::filesystem::path WriteFile(const std::string& text) {
  const auto path = CreateTestDir() / "values.txt";
  std::ofstream(path) << text;
  return path;
}

TEST(ReadNamedValues, ReadsNamesWithSpacesAndSkipsComments) {
  const auto values =
      ReadNamedValues(WriteFile("# NAME A B\n"
                                "\n"
                                "a.jpg 1 -2.5\r\n"
                                "cam 2/my photo.jpg\t3e-1  4\n"),
                      /*num_values=*/2,
                      "test");
  ASSERT_EQ(values.size(), 2);
  EXPECT_EQ(values.at("a.jpg"), (std::vector<double>{1, -2.5}));
  EXPECT_EQ(values.at("cam 2/my photo.jpg"), (std::vector<double>{0.3, 4}));
}

TEST(ReadNamedValues, NamesTheInvalidLine) {
  for (const std::string line : {"b.jpg 1",
                                 "b.jpg 1 x",
                                 "b.jpg 1 2x",
                                 "b.jpg 1 nan",
                                 "1 2",
                                 "a.jpg 3 4"}) {
    try {
      ReadNamedValues(WriteFile("a.jpg 1 2\n" + line + "\n"),
                      /*num_values=*/2,
                      "test");
      ADD_FAILURE() << line;
    } catch (const std::invalid_argument& error) {
      EXPECT_NE(std::string(error.what()).find("test file, line 2"),
                std::string::npos)
          << error.what();
    }
  }
}

}  // namespace
}  // namespace internal
}  // namespace colmap
