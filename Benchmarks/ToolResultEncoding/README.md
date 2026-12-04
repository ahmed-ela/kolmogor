# Verified tool latency

The fixtures time four distinct operations; the results are not additive. Measurements below are medians of 11 timed samples on the same Mac mini, running the same Swift debug fixtures against the base implementation and this change. No live website, account, or inference service is required.

| Operation | Before | After | After, repeat |
| --- | ---: | ---: | ---: |
| Read a real WebKit page with 160 paragraphs in a 64-level subtree, through the browser broker | 14.19 ms | 9.29 ms | 10.48 ms |
| Encode a long escaped browser field and its receipt at the broker boundary (no WebKit) | 0.79 ms | 0.45 ms | 0.53 ms |
| Decode a native edit call containing 512 lines of escaped patch text | 2.69 ms | 1.38 ms | 1.65 ms |
| Build the last-turn review of a generated 256-hunk diff | 7.32 ms | 2.49 ms | 1.95 ms |

The fixtures also check visible content after a style change, exact receipt/field content, literal patch bytes, and stable review identities. To run them on macOS:

```sh
KOLMOGOR_TOOL_TIMINGS=1 swift test --filter 'testManyHunksKeepExactPatchReviewIdentities|testLongBrowserReadTimingsKeepExactReceiptAndField|testLargeLiteralEditDeliveryPreservesEscapedPatchBytes|testDeepDOMBrowserReadReportsOnlyCurrentlyVisibleText'
```

For isolated release-optimized encoding costs, use the A/B benchmark below. It checks output byte equality first, alternates execution order, and discards the first round.

```sh
swiftc -O -whole-module-optimization Sources/Computa/Runtime/ToolResultEncoding.swift Benchmarks/ToolResultEncoding/main.swift -o /tmp/kolmogor-encoding-bench
/tmp/kolmogor-encoding-bench
```

These numbers measure local host processing, not network, model generation, user approval, or website readiness. The edit-delivery benchmark does not time writing to disk. To check actual file effects, including stale/malformed rejection before a valid retry, use the opt-in tests with their bundled runtime prerequisites:

```sh
COMPUTA_FILE_EDITING_ENGINE_TEST=1 swift test --filter 'RuntimeFileEditingLiveTests/test(AllWebsiteModelIDsUseNativePatchCommandAndAggregateDiffWithoutChrome|MalformedAndStaleContextPatchesRejectWithoutWritesBeforeExplicitValidRetry)'
```
