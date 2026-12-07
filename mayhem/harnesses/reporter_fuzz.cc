// reporter_fuzz — libFuzzer harness for benchmark registration + the three reporters.
//
// Input-controlled strings flow through the public API exactly as a user's benchmark binary would
// pass them: RegisterBenchmark(name, fn) with fuzzed names, argument names and values, time unit,
// repetitions and aggregate settings; State::SetLabel / SkipWithError / SkipWithMessage /
// SetItemsProcessed / SetBytesProcessed and user counters (names, values, flags, base); then
// RunSpecifiedBenchmarks(&reporter, spec) with a fuzzed filter spec (regex, '-' negative filter)
// into a Console, JSON or CSV reporter. Reaches benchmark_register.cc (FindBenchmarks, arg naming),
// benchmark_name.cc, re.h, the runner, statistics.cc, counter.cc, string_util.cc and the reporters'
// escaping/formatting.
//
// State kept across inputs and why it is safe: registered benchmarks are cleared with
// ClearRegisteredBenchmarks() after every input; reporter streams are per-input ostringstreams;
// FLAGS_* are never changed by this harness. AddCustomContext() is not used because its global map
// is only released by Shutdown(), which does not reset the pointer (a later call would use freed
// memory), so context cannot be reset per input; --benchmark_context is covered by cli_fuzz.
//
// Preconditions honoured from the library's own BM_CHECK contracts:
// - benchmark_register.cc: Args() and ArgNames() get the same number of entries; Iterations(n) has
//   n > 0.
// - csv_reporter.cc (CSVReporter::ReportRuns): "All counters must be present in each run". The CSV
//   column header is written once, from the user counters of the first reported batch, and every
//   later run may only use counter names already in it. So the reporter is chosen first, and when it
//   is the CSV reporter one counter-name set is drawn per input and every benchmark sets exactly
//   those counters (values, flags and OneK still vary per benchmark). A skipped run carries no
//   counters (benchmark_runner.cc only copies them for non-skipped runs), so under CSV a benchmark
//   may skip only when that shared name set is empty. Console and JSON have no such contract and
//   keep fully independent per-benchmark counters and skips.
#include <fuzzer/FuzzedDataProvider.h>

#include <benchmark/benchmark.h>

#include <cstdint>
#include <memory>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

namespace {

struct CounterSpec {
  std::string name;
  double value;
  benchmark::Counter::Flags flags;
  benchmark::Counter::OneK onek;
};

struct BenchSpec {
  std::string label;
  std::string skip_msg;
  int skip_kind;  // 0 none, 1 error, 2 message
  int64_t items;
  int64_t bytes;
  std::vector<CounterSpec> counters;
};

}  // namespace

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
  FuzzedDataProvider fdp(data, size);

  // 0 console, 1 JSON, 2 CSV. Chosen up front because CSV constrains the counters (see header).
  const int which = fdp.ConsumeIntegralInRange<int>(0, 2);
  const bool csv = which == 2;
  std::vector<std::string> csv_counter_names;
  if (csv) {
    const int n = fdp.ConsumeIntegralInRange<int>(0, 3);
    for (int c = 0; c < n; ++c) csv_counter_names.push_back(fdp.ConsumeRandomLengthString(24));
  }

  const int nbench = fdp.ConsumeIntegralInRange<int>(1, 3);
  for (int b = 0; b < nbench; ++b) {
    auto spec = std::make_shared<BenchSpec>();
    std::string name = fdp.ConsumeRandomLengthString(48);
    spec->label = fdp.ConsumeRandomLengthString(48);
    spec->skip_kind = fdp.ConsumeIntegralInRange<int>(0, 4);  // 3,4 -> none
    if (csv && !csv_counter_names.empty()) spec->skip_kind = 0;  // CSV contract, see header
    if (spec->skip_kind > 0 && spec->skip_kind < 3) spec->skip_msg = fdp.ConsumeRandomLengthString(32);
    spec->items = fdp.ConsumeIntegral<int64_t>();
    spec->bytes = fdp.ConsumeIntegral<int64_t>();
    const int ncounters =
        csv ? static_cast<int>(csv_counter_names.size()) : fdp.ConsumeIntegralInRange<int>(0, 3);
    for (int c = 0; c < ncounters; ++c) {
      CounterSpec cs;
      cs.name = csv ? csv_counter_names[c] : fdp.ConsumeRandomLengthString(24);
      cs.value = fdp.ConsumeFloatingPoint<double>();
      cs.flags = static_cast<benchmark::Counter::Flags>(fdp.ConsumeIntegralInRange<int>(0, 31));
      cs.onek = fdp.ConsumeBool() ? benchmark::Counter::kIs1024 : benchmark::Counter::kIs1000;
      spec->counters.push_back(std::move(cs));
    }

    auto* bm = benchmark::RegisterBenchmark(name, [spec](benchmark::State& state) {
      for (auto _ : state) {
        benchmark::DoNotOptimize(spec.get());
      }
      if (spec->skip_kind == 1) state.SkipWithError(spec->skip_msg);
      if (spec->skip_kind == 2) state.SkipWithMessage(spec->skip_msg);
      state.SetLabel(spec->label);
      state.SetItemsProcessed(spec->items);
      state.SetBytesProcessed(spec->bytes);
      for (const CounterSpec& cs : spec->counters) {
        state.counters[cs.name] = benchmark::Counter(cs.value, cs.flags, cs.onek);
      }
    });

    const int nargs = fdp.ConsumeIntegralInRange<int>(0, 2);
    if (nargs > 0) {
      const int nlists = fdp.ConsumeIntegralInRange<int>(1, 3);
      for (int l = 0; l < nlists; ++l) {
        std::vector<int64_t> args;
        for (int a = 0; a < nargs; ++a) args.push_back(fdp.ConsumeIntegral<int64_t>());
        bm->Args(args);
      }
      if (fdp.ConsumeBool()) {
        std::vector<std::string> names;
        for (int a = 0; a < nargs; ++a) names.push_back(fdp.ConsumeRandomLengthString(16));
        bm->ArgNames(names);
      }
    }
    static const benchmark::TimeUnit kUnits[] = {benchmark::kNanosecond, benchmark::kMicrosecond,
                                                 benchmark::kMillisecond, benchmark::kSecond};
    bm->Unit(kUnits[fdp.ConsumeIntegralInRange<int>(0, 3)]);
    bm->Iterations(fdp.ConsumeIntegralInRange<int64_t>(1, 3));
    bm->Repetitions(fdp.ConsumeIntegralInRange<int>(1, 3));
    if (fdp.ConsumeBool()) bm->ReportAggregatesOnly(fdp.ConsumeBool());
    if (fdp.ConsumeBool()) bm->DisplayAggregatesOnly(fdp.ConsumeBool());
    if (fdp.ConsumeBool()) bm->UseRealTime();
  }

  std::string filter = fdp.ConsumeRandomLengthString(64);
  if (filter.empty()) filter = ".";

  std::ostringstream out, err;
  std::unique_ptr<benchmark::BenchmarkReporter> reporter;
  if (which == 0) {
    reporter.reset(new benchmark::ConsoleReporter(
        static_cast<benchmark::ConsoleReporter::OutputOptions>(fdp.ConsumeIntegralInRange<int>(0, 3))));
  } else if (which == 1) {
    reporter.reset(new benchmark::JSONReporter());
  } else {
    reporter.reset(new benchmark::CSVReporter());
  }
  reporter->SetOutputStream(&out);
  reporter->SetErrorStream(&err);

  benchmark::RunSpecifiedBenchmarks(reporter.get(), filter);
  benchmark::ClearRegisteredBenchmarks();
  return 0;
}
