// cli_fuzz — file-input (AFL) target for benchmark's command-line interface.
//
// The input file is split on '\n' (and NUL) into argv[1..] and handed to the public entry
// points every benchmark binary uses: benchmark::Initialize() (flag parsing in
// commandlineflags.cc: ParseInt32/ParseDouble/ParseKvPairs/Parse*Flag, --benchmark_min_time,
// --benchmark_filter regex, --benchmark_context, --benchmark_perf_counters, format/time-unit/colour
// selection) and RunSpecifiedBenchmarks() (registration filter, the runner, all three reporters).
//
// Initialize() calls exit() on an invalid flag value (PrintUsageAndExit), which is why this is a
// one-input-per-process file target and not a libFuzzer harness.
//
// One argument is dropped: --benchmark_out=<path> opens an arbitrary path for writing, so it would
// let an input create files outside the scratch dir; the remaining arguments still reach the parser.
// Every registered benchmark pins Iterations(1) and Repetitions(2) so a fuzzed --benchmark_min_time
// or --benchmark_repetitions cannot turn one execution into a minutes-long timing loop (per-benchmark
// settings take precedence over the flags in BenchmarkRunner); the flag values are still parsed.
#include <benchmark/benchmark.h>

#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>
#include <string>
#include <vector>

static void BM_counters(benchmark::State& state) {
  for (auto _ : state) {
    benchmark::DoNotOptimize(state.range(0));
  }
  state.counters["rate"] = benchmark::Counter(static_cast<double>(state.range(0)),
                                              benchmark::Counter::kIsRate);
  state.counters["inv"] = benchmark::Counter(3.0, benchmark::Counter::kInvert,
                                             benchmark::Counter::kIs1024);
  state.SetLabel("label,with \"quotes\"");
  state.SetItemsProcessed(state.range(0));
  state.SetBytesProcessed(state.range(0) * 1024);
  state.SetComplexityN(state.range(0));
}
BENCHMARK(BM_counters)
    ->ArgName("n")
    ->RangeMultiplier(2)
    ->Range(1, 8)
    ->Complexity()
    ->Iterations(1)
    ->Repetitions(2);

static void BM_pair(benchmark::State& state) {
  for (auto _ : state) {
    benchmark::DoNotOptimize(state.range(0) + state.range(1));
  }
  if (state.range(1) == 2) state.SkipWithError("skipped on purpose");
}
BENCHMARK(BM_pair)
    ->ArgNames({"a", "b"})
    ->ArgsProduct({{1, 4}, {1, 2}})
    ->Unit(benchmark::kMicrosecond)
    ->Iterations(1)
    ->Repetitions(2);

static void BM_plain(benchmark::State& state) {
  for (auto _ : state) {
    benchmark::ClobberMemory();
  }
}
BENCHMARK(BM_plain)->Iterations(1)->Repetitions(2)->ReportAggregatesOnly(false);

int main(int argc, char** argv) {
  if (argc < 2) {
    std::fprintf(stderr, "usage: %s <args-file>\n", argv[0]);
    return 2;
  }
  std::ifstream in(argv[1], std::ios::binary);
  if (!in) {
    std::perror(argv[1]);
    return 2;
  }
  std::string data((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());

  std::vector<std::string> args;
  std::string cur;
  for (char c : data) {
    if (c == '\n' || c == '\0') {
      args.push_back(cur);
      cur.clear();
    } else {
      cur.push_back(c);
    }
  }
  if (!cur.empty()) args.push_back(cur);

  static const char kOut[] = "--benchmark_out=";
  std::vector<char*> fargv;
  fargv.push_back(argv[0]);
  for (std::string& a : args) {
    if (a.compare(0, sizeof(kOut) - 1, kOut) == 0) continue;
    fargv.push_back(&a[0]);
  }
  fargv.push_back(nullptr);
  int fargc = static_cast<int>(fargv.size()) - 1;

  benchmark::Initialize(&fargc, fargv.data());
  benchmark::RunSpecifiedBenchmarks();
  benchmark::Shutdown();
  return 0;
}
