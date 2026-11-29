# Public data for transcript cleanup fine-tuning

Research date: 2026-11-29. Licences were read from Hugging Face API metadata, GitHub repo metadata or the dataset's own page on that date unless marked *(unverified)*. "Fit" rates how directly a source maps to cleanup pairs (raw ASR text → clean written text, no rephrasing).

## Bottom line

- **One source covers most of the gap: NVIDIA Granary-v2** (Hugging Face card created 2026-10-28, updated 2026-11-10). It gives three aligned text targets for the same utterance in 48 languages: a spoken-form verbatim transcript, a written form with disfluencies, and a written form without them. That is our task almost exactly, and the licence allows commercial use.
- **No large, permissively licensed, human-annotated disfluent→fluent set exists beyond English.** DISCO (EN/DE/FR) is small and has no licence. PRESTO (CC BY 4.0) has German disfluency and German code-mixing utterances, but no fluent targets.
- **Real ASR errors are best produced in-house.** We can run our own recognizer over corpora that ship reference transcripts. The public n-best sets are mostly English or built on read speech, and some carry licence problems inherited from their sources.
- **Text-only correctors damage correct input.** An October 2026 study found that text-only LLM correction broke 13–32% of already-correct transcripts, and that grounding the correction in audio cut this to 1–3% ([arXiv 2610.30385](https://arxiv.org/abs/2610.30385), 2026-10). Any mix should therefore contain plenty of inputs that need little or no change.

## 1. Disfluent → fluent pairs

| Dataset | Languages | Size | Speech | Pairs | Licence | Where | Fit |
|---|---|---|---|---|---|---|---|
| **Granary-v2** `itn_raw`→`itn_clean` | 48, incl. EN DE FR ES IT NL PT PL | labels for ~420k h; 155k h pass the quality gate | VoxPopuli (parliament, semi-spontaneous) is 80%; the rest is mostly read (MLS, LibriLight, Common Voice, FLEURS), plus AMI meetings and People's Speech | the same utterance as `tn_raw` (spoken form, punctuated and cased), `itn_raw` (written, disfluencies kept) and `itn_clean` (written, fillers, repetitions and false starts removed) | OpenMDW-1.1 (permissive); the People's Speech subset is **CC BY-SA 4.0** | `nvidia/Granary-v2` (label manifests only; the audio comes from each source) | **High** |
| DISCO (EMNLP Findings 2023) | EN, DE, FR, HI | about 3k pairs per language *(per the search summary; the repo's xlsx sizes look consistent)* | written disfluent versions of voice-assistant commands | parallel disfluent/fluent sentences with disfluency-type labels | **No licence file**, so all rights are reserved by default. The source sentences are CC BY 4.0. Ask the authors before training on it. | github.com/vineet2104/DISCO (last push 2023-10-31) | High in style; short commands only |
| PRESTO (Google, 2023) | DE, EN, ES, FR, HI, JA | 550k+ conversations | human-written assistant requests | subsets `de-DE_disfluency` and `de-DE_code-mixing` are labelled, but have **no fluent target** | **CC BY 4.0** | github.com/google-research-datasets/presto | Medium: input material for the teacher |
| German DisfluencySpeech (nyra, arXiv 2607.18934, 2026-07) | DE | 202 utterances | read with controlled disfluencies | verbatim and intended transcripts | repo licence NOASSERTION | github.com/nyrahealth/CrisperWhisper | Evaluation only |
| DisfluencySpeech | EN | about 10 h | Switchboard transcripts re-read by one speaker | verbatim, intermediate and clean transcripts | labelled Apache-2.0, but **derived from LDC Switchboard text** | `amaai-lab/DisfluencySpeech` (2024-06) | Medium; licence risk |
| Switchboard / Fisher (Treebank-3, NXT) | EN | ~1.1k conversations annotated | spontaneous telephone speech | EDITED/INTJ spans you can strip to get fluent text | **LDC licence, paid, not redistributable** | catalog.ldc.upenn.edu/LDC99T42 | High for English, but blocked by the licence |
| KIT Lecture Corpus (LREC 2014) | DE (also EN meetings) | ~104k disfluency-annotated German tokens | spontaneous lectures | token-level disfluency labels | availability and licence *(unverified)* | lrec-conf.org/proceedings/lrec2014/pdf/311_Paper.pdf | Ideal German content, but probably not obtainable |
| Kundu et al. 2022 | HI, BN, MR | small | synthetic | parallel | see repo | github.com/RKKUNDU/zero-shot-disfluency-detection | Outside our languages |

Spontaneous German with NC terms, so unusable for us: ASR-GCSC (6.55 h of conversation, **CC BY-NC-ND 4.0**, MagicHub).

## 2. Punctuation and truecasing

| Dataset | Languages | Size | Source | Licence | Where | Fit |
|---|---|---|---|---|---|---|
| SEPP-NLG 2021 | EN DE FR IT | Europarl-scale; lowercased tokens with sentence-end and punctuation labels | parliament transcripts (edited, not verbatim) | CC BY 4.0 per the search summary *(the task site itself states no licence)*. Europarl: "not aware of any copyright restrictions" ([statmt.org/europarl](https://www.statmt.org/europarl)) | sites.google.com/view/sentence-segmentation (data v5, 2021-06-08) | Low to medium: formal register |
| Europarl | 21 EU languages | ~2M sentences per language | as above | as above | `Helsinki-NLP/europarl` | Low to medium |
| VoxPopuli transcribed subset | 16 (EN DE FR ES IT NL PL …) | ~1.8k h | parliament speech; `raw_text` is cased and punctuated | **CC0** | `facebook/voxpopuli` (2026-01) | Medium |
| LibriSpeech-PC | EN | ~1k h | read audiobooks, punctuation and case restored | CC BY 4.0 | openslr.org/145 | Low to medium |
| FineWeb-2 (strip, then restore) | 1000+ | huge | web text | ODC-BY | `HuggingFaceFW/fineweb-2` | Low: written register. Horizon-Labs trained its 88-language punctuation models on it ([model card](https://huggingface.co/Horizon-Labs/punctuation-restoration-small), 2026) but did not release its spoken-style data |
| PolEval 2021 | PL | 36 h | read Wikipedia texts, one part conversational | **CC BY-NC-ND 4.0** | `clarin-pl/2021-punctuation-restoration` | Excluded (NC) |

The fullstop models ([SwissText 2021](https://ceur-ws.org/Vol-2957/sepp_paper4.pdf)) were trained on SEPP-NLG. For an LLM, punctuation comes for free from any cleaned target. We need no dedicated set unless evaluation shows a gap.

## 3. Real ASR errors with references

| Dataset | Languages | Size | Speech | Pairs | Licence | Where | Fit |
|---|---|---|---|---|---|---|---|
| CoVoGER (EMNLP 2025) | ASR in 15 languages: **DE, EN**, AR CA CY ET FA ID JA LV SL SV TA TR ZH; no FR/ES/IT/NL/PT/PL | — | **read** (Common Voice 20, CoVoST 2) | 5-best hypotheses from Whisper and SeamlessM4T → reference | CC BY 4.0. **SeamlessM4T is a CC BY-NC model**, so check which hypotheses come from it. | `PeacefulData/CoVoGER` (2026-04) | Medium; useful for evaluation |
| HyPoradise (NeurIPS 2023) / GenSEC Task 1 (SLT 2024) | EN | 316.8k pairs | mixed: LibriSpeech, CHiME-4, WSJ, Switchboard, TED-LIUM, LRS2, CORAAL *(sources per the paper)* | n-best → reference | labelled MIT / Apache-2.0, but **built on LDC, NC (TED-LIUM) and research-only (LRS2) material** | `PeacefulData/HyPoradise-v0`, `GenSEC-LLM/SLT-Task1-Post-ASR-Text-Correction` | Medium; licence-tainted |

**Corpora for producing our own hypotheses** (run our production ASR, keep the reference):

| Corpus | Languages | Size | Speech | Licence | Where |
|---|---|---|---|---|---|
| **Common Voice Spontaneous Speech v5.0** (2026-09-18) | 80 | 302 h validated in total; German v3.0 had only 1.24 h | **spontaneous** answers to prompts | CC0; the Mozilla Data Collective terms forbid re-hosting or identifying speakers | mozilladatacollective.com |
| **VoxPopuli** | 16 | ~1.8k h | **semi-spontaneous** parliament speech; the references are edited official records | CC0 | `facebook/voxpopuli` |
| AMI | EN | ~100 h | **spontaneous** meetings | CC BY 4.0 | via the Lhotse recipe |
| Common Voice Scripted v27 | 295 | 42.6k h | read | CC0 (the same Data Collective terms) | mozilladatacollective.com |
| FLEURS | 102 | ~12 h per language | read | CC BY 4.0 | `google/fleurs` |
| Multilingual LibriSpeech | EN DE NL FR ES IT PT PL | ~50k h, mostly EN | read audiobooks; references lowercased without punctuation | CC BY 4.0 | `facebook/multilingual_librispeech` |
| CoVoST 2 | 21→EN | ~2.9k h | read | CC0 *(not in the HF metadata; per the paper)* | `fixie-ai/covost2` |
| YODAS | 100+ | ~500k h | spontaneous (YouTube) | CC BY 3.0, captions noisy | `espnet/yodas` |
| Emilia | EN ZH DE FR JA KO | ~100k h+ | spontaneous | HF tag says CC BY 4.0; the original subset was **CC BY-NC** *(unverified)* | `amphion/Emilia-Dataset` (gated) |

## 4. Inverse text normalization (spoken → written)

| Source | Languages | Pairs | Licence | Where | Fit |
|---|---|---|---|---|---|
| **Granary-v2** `tn_raw`→`itn_raw` | 48 | spoken-form → written-form transcript (numbers, dates, money, units) | OpenMDW-1.1 | `nvidia/Granary-v2` | **High**, but number density depends on the source |
| NeMo text-processing (WFST grammars) | ITN directories: EN DE ES FR PT RU SV and others; **no IT/NL/PL ITN** | generate pairs: run TN on number-heavy written text to get the spoken form, and keep the original as the target | Apache-2.0 (pushed 2026-11-25) | github.com/NVIDIA/NeMo-text-processing | High as a generator |
| Google Text Normalization (Sproat & Jaitly) | EN, RU, **PL** | token-level written ↔ spoken | Kaggle *(licence unverified)* | kaggle.com/richardwilliamsproat/text-normalization-for-english-russian-and-polish | Medium |
| PolyNorm-Benchmark (Apple, EMNLP Industry 2025) | DE EN ES FR IT LT ZH JA | TN for TTS | *(release and licence unverified)* | [arXiv 2511.03080](https://arxiv.org/abs/2511.03080) | Evaluation, if available |
| nvidia/Numb3rs | EN | written/spoken with audio | **CC BY-NC-SA 4.0** | `nvidia/Numb3rs` | Excluded (NC) |

## 5. Synthetic generation (fallback)

- **Disfluency injection**
  - *Rule-based:* LARD ([LREC 2022](https://aclanthology.org/2022.lrec-1.249)) injects repetitions, replacements and restarts into fluent text. The method is simple to port; its repo licence is NOASSERTION.
  - *LLM-based:* an LLM generates disfluent sentences from fluent ones ([arXiv 2403.08229](https://arxiv.org/abs/2403.08229), 2024; [Marie, ACL Findings 2023](https://aclanthology.org/2023.findings-acl.728.pdf); [arXiv 2412.12710](https://arxiv.org/abs/2412.12710), LoRA insertion).
  - With GLM-5 as the generator, every language becomes reachable. Prompt it with real disfluency patterns per language (German "äh", "also", restarts) taken from PRESTO and DISCO.
- **ASR-error simulation**
  - DARAG ("Failing Forward", [ACL Findings 2025](https://aclanthology.org/2025.findings-acl.125.pdf)) chains LLM-written text → TTS → ASR, which yields realistic error distributions.
  - With our own recognizer at the end of that chain, the errors are the ones we will see in production.
  - Granary-v2's open pipeline ([NeMo Curator tutorial](https://github.com/NVIDIA-NeMo/Curator/tree/main/tutorials/audio/granary_v2)) is a template for prompt-per-transform labelling.
- **Code-switching source text:** the Denglisch corpus has 230k German-English Reddit sentences under CC BY 4.0 ([SIGTYP 2023](https://aclanthology.org/2023.sigtyp-1.5)). Convert them to spoken form with the teacher (or run them through TTS → ASR), then clean them.

## Recommended mix

Use public data mainly as **inputs**, and let GLM-5 produce every target, so that one style governs all pairs. Use the Granary-v2 `itn_clean` and DISCO targets as agreement checks to filter teacher outputs, not as targets directly. Strip casing and punctuation from inputs wherever our recognizer would.

| Need | Source | Contributes |
|---|---|---|
| German and English backbone | Granary-v2 `de`/`en` (VoxPopuli, AMI, People's Speech; leave out the CC BY-SA People's Speech records if share-alike is unwanted) | varied spoken content, disfluencies, ITN |
| Real recognizer errors | our ASR over CV Spontaneous (DE, EN-adjacent, FR, ES, IT, NL, PL, PT where present), VoxPopuli, and some FLEURS and MLS | true error patterns and misrecognized terms; spontaneous speech where available |
| German disfluencies and mixed DE/EN | PRESTO `de-DE_disfluency` and `de-DE_code-mixing`; Denglisch text through the teacher (and optionally TTS → ASR); Granary-v2 `code_switched_text` for `de` | the mixed-language variety our own data lacks |
| Numbers | Granary-v2 `tn_raw`→`itn_raw`; NeMo TN on number-dense German and English text | the formatting coverage our own data lacks |
| Other languages | **French, Spanish, Italian, Dutch, Polish** (Portuguese as a sixth): Granary-v2 plus our own ASR over VoxPopuli and CV Spontaneous; LLM disfluency injection where the material is thin | breadth at a few hundred examples per language |
| Identity / no-op cases | already-clean Granary and FLEURS utterances | guards against over-editing ([arXiv 2610.30385](https://arxiv.org/abs/2610.30385)) |
| Evaluation only | German DisfluencySpeech (202 utterances), Perle-ai DE-EN code-switch set (300 utterances, MIT, `Perle-ai/ASR_Code_Switch`), CoVoGER `de`/`en`, DISCO | held-out checks |

**Licence flags to settle before training.** Treat these as excluded: DISCO (no licence), HyPoradise and GenSEC (upstream LDC/NC sources), DisfluencySpeech (Switchboard-derived), Switchboard and Fisher (LDC), PolEval 2021, ASR-GCSC and Numb3rs (NC). Granary-v2 labels were written by Qwen3.6-27B and Gemma (open weights), not by Claude or OpenAI models. Whisper hypotheses in CoVoGER come from MIT-licensed open weights, not from the OpenAI API, but confirm that this reading fits our policy.
