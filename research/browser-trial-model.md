# Which low-cost models merit a sponsored Rui trial?

Checked December 15, 2026 against Rui `b638ada891fe4e8ae36b52ac0f3934945e356fc6` and public provider pages. No inference, account probes or paid calls. These are candidates for an experiment, not measured coding results or approval to launch.

Test **GPT-6 Luna over Responses first**, with explicit low effort. It has the lowest modeled cold cost, existing [catalog metadata](../src/model_catalog_snapshot.zig) and a close fit to Rui’s stateless [Responses encoder](../src/codecs/responses.zig). Compare **DeepSeek Flash with thinking off** on the same tasks. Its low cache-hit rate in dollars could reward long stable prefixes. Use **Terra** as a quality comparator if cheap models struggle. Three growing requests already consume 71% of the allowance on Terra. Choose by completed tasks per dime and latency. Prepare a separate matching intro for each candidate. [Rui’s replay contract](../docs/contracts/model-io.md) does not qualify switching models mid-Session.

## Live rate card

USD per million text tokens, standard interactive traffic. Writes are the full rate for tokens written. No priority, batch, regional premiums or hosted tools. Recheck at release and record the returned model ID.

| Model ID and source | Fresh input | Cached read | Write 30m / 12h | Output | Context / max output |
|---|---:|---:|---:|---:|---:|
| [deepseek-flash](https://api-docs.deepseek.com/quick_start/pricing) peak | 0.30 | 0.006 | use miss | 1.20 | 1M / 384K |
| Same, off-peak | 0.15 | 0.003 | use miss | 0.60 | same |
| [gpt-6-luna](https://developers.openai.com/api/docs/models/gpt-6-luna/) | 0.10 | 0.01 | 0.125 / 0.25 | 0.50 | 1.05M / 128K |
| [gpt-6.1-terra](https://developers.openai.com/api/docs/models/gpt-6.1-terra/) | 1.00 | 0.05 | 1.25 / 2.50 | 5.00 | 1.05M / 128K |

[DeepSeek](https://api-docs.deepseek.com/quick_start/pricing) serves V4.1-Flash-1214 behind `deepseek-flash` and retired-model aliases `deepseek-v4-flash` and `deepseek-v4-flash-vision-exp`. Peak is weekdays 01–04 and 06–10 UTC excluding Chinese public holidays. Budget at peak. [OpenAI pricing](https://developers.openai.com/api/docs/pricing/) distinguishes cache writes. Above 272K input both model cards specify double input/cache and 1.5× output for the whole request. Keep the trial far below that. Skip [GPT-5 nano](https://developers.openai.com/api/docs/models/gpt-5-nano/) (shut down) and [GPT-5.4 nano](https://developers.openai.com/api/docs/models/gpt-5.4-nano/) (deprecated).

## What ten cents buys

Visiting costs zero inference. Assume the first typed follow-up sends 12K tokens including instructions, schemas, prepared history and question. Each request generates 1K billable tokens including any reasoning. Each tool round adds those 1K plus 2K result tokens to replay. No hits, retries, images or compaction. Charge all OpenAI input as 30-minute writes for this scenario. Verify write policy before budgeting. Request n starting at zero costs `((12000 + 3000*n)*input_rate + 1000*output_rate)/1000000` dollars.

| Scenario | First request | After tool | After second tool | Three total | Requests fitting $0.10 with continued growth |
|---|---:|---:|---:|---:|---:|
| Luna | $0.002 | $0.002375 | $0.00275 | $0.007125 | 18 |
| Flash peak | $0.0048 | $0.0057 | $0.0066 | $0.0171 | 10 |
| Flash off-peak | $0.0024 | $0.00285 | $0.0033 | $0.00855 | 16 |
| Terra | $0.020 | $0.02375 | $0.0275 | $0.07125 | 3 |

One user question can consume all three requests. With 12K hits on request two, peak Flash drops to $0.002172 and Luna to $0.000995. At Luna’s 12h write rate the cold three cost $0.01275. These are examples. Measure tokenized release history and real tool result sizes. At $10/day the pool funds 100 full grants if fully used. Reserve worst-case input and capped output atomically against both balances before each upstream attempt, reconcile actual usage including cache categories, and hold ambiguous charges after disconnects. Enforce model, effort, tier, tool and size limits server-side.

## Protocol and failure checks

- [Rui codecs](../src/codecs.zig) separate Responses, Messages and Chat. [Responses](../src/codecs/responses.zig) requests streaming, parallel calls, `store:false` and encrypted reasoning. The OpenAI cards above support streaming and functions. Prefer [Responses function calls](https://developers.openai.com/api/docs/guides/function-calling/) with ordered output items and matching `call_id` results, preserving [reasoning items](https://developers.openai.com/api/docs/guides/reasoning/) across tool calls. Luna Chat functions require effort `none`.
- [DeepSeek Responses](https://api-docs.deepseek.com/guides/responses_api/) supports function calls and SSE argument deltas. Replay full history as it lacks `previous_response_id`. It accepts plain reasoning content but cannot replay encrypted reasoning or summaries. Start with `reasoning.effort=none` from the intro onward. Verify Rui’s include field, tool schemas, parallel IDs and terminal events. Never strip required state to retry. [DeepSeek thinking](https://api-docs.deepseek.com/guides/thinking_mode) defaults on. Chat with tools requires replaying `reasoning_content` or risks HTTP 400. [Rui Chat](../src/codecs/chat_completions.zig) lacks that replay and expects a finish followed by `[DONE]`. DeepSeek Responses instead ends with completed, incomplete or failed. Only accept successful completion for executing complete calls.
- [DeepSeek errors](https://api-docs.deepseek.com/quick_start/error_codes) and [OpenAI errors](https://developers.openai.com/api/docs/guides/error-codes/) distinguish overload from bad requests. Surface schema/auth errors, insufficient balance and spend limits immediately. Back off only for transient throttling or overload within budget. Simulate malformed arguments, truncation, a lost final usage event and disconnection after a tool. Verify no duplicate execution or free retry.

## Public access gates

Keep keys on the sponsor server. Offer a constrained Rui application, never an unrestricted API relay. Before sending anything explain that prompts, replayed history, file excerpts and terminal output may leave the device. Warn against secrets. Minimize logs and agree retention, deletion, age, territory and abuse controls before rollout.

- [DeepSeek Open Platform terms](https://cdn.deepseek.com/policies/en-US/deepseek-open-platform-terms-of-service.html) §§1–5 contemplate downstream apps, forbid browser key exposure and require end-user compliance, security measures, advance privacy disclosure, consent or another legal basis and rights handling. Review branding restrictions and [conduct rules](https://cdn.deepseek.com/policies/en-US/deepseek-terms-of-use.html). §5.5 excludes downstream users from the provider privacy policy. Obtain written API retention, training and processing-location terms before selection. Stateless replay alone gives no such guarantee.
- [OpenAI Services Agreement](https://openai.com/policies/services-agreement/) §§2–3 allows customer apps and assigns end-user compliance to the sponsor, including parental consent for minors. Check [usage policies](https://openai.com/policies/usage-policies/) and eligible regions. [API data controls](https://developers.openai.com/api/docs/guides/your-data/) list no training by default and normally up to 30 days of abuse logs for Responses. `store:false` does not remove those logs. Check cache retention separately. Neither review establishes blanket authorization for anonymous worldwide use.

After separate authorization, run the real release Host through the proposed proxy. Confirm account access, returned IDs, cache write/read billing against invoices, time to first text and total time. Repeat a source question requiring file citations, a small edit with a passing command, parallel reads and a resumed follow-up after reload. Compare correctness, tool validity, replay fidelity and total billed cost including failures. Test exhaustion during a loop and verify that local files and terminal remain usable.
