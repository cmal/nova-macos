// wubi_lm_filter: GPT-2 whole-sentence reranking for shape-code (Wubi) input.
//
// Unlike nova_lm.cc this filter has NO pinyin/shuangpin assumptions: it does not read
// charmap.tsv, does not run a code-constrained beam and does not parse nova_tree.
// It only scores whole candidate sentences as character sequences, which is what the
// GPT-2 model actually consumes (see nova_lm.cc's score(): "GPT-2 sees only the characters").
//
// Pipeline it is designed for:
//   Wubi sentence decoder (Lua) yields N whole-sentence candidates
//   -> wubi_lm_filter scores each with GPT-2 + committed-text left context
//   -> reorders them so the highest-probability sentence is first.
//
// Config (in the schema):
//   wubi_lm:
//     enabled: true
//     model: wubi_lm/gpt2.gguf        # path under user_data_dir / shared_data_dir, or absolute
//     context: 30                     # committed characters used as left context
//     threads: 4
//     min_sentences: 2                # only rerank when at least this many sentences present

#include <rime/candidate.h>
#include <rime/common.h>
#include <rime/composition.h>
#include <rime/config.h>
#include <rime/context.h>
#include <rime/deployer.h>
#include <rime/engine.h>
#include <rime/filter.h>
#include <rime/registry.h>
#include <rime/schema.h>
#include <rime/service.h>
#include <rime/translation.h>
#include <rime_api.h>

#ifndef _WIN32
#include <dlfcn.h>
#endif

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <functional>
#include <memory>
#include <mutex>
#include <numeric>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

#include "tree_lm.h"

namespace wubi_lm {

using std::string;
using std::u32string;
using std::vector;
using nova_lm::TreeLM;

static u32string decode_utf8(const string &s) {
  u32string out;
  for (size_t i = 0; i < s.size();) {
    unsigned char c = s[i];
    int n = c < 0x80 ? 1 : c < 0xe0 ? 2 : c < 0xf0 ? 3 : 4;
    char32_t cp = n == 1 ? c : c & (0x7f >> n);
    for (int k = 1; k < n && i + k < s.size(); k++) cp = (cp << 6) | (s[i + k] & 0x3f);
    out.push_back(cp);
    i += n;
  }
  return out;
}

static string resolve(const string &file) {
  if (file.empty() || file[0] == '/') return file;
  auto &deployer = rime::Service::instance().deployer();
  for (const auto &dir : {deployer.user_data_dir, deployer.shared_data_dir}) {
    auto p = dir / file;
    if (std::ifstream(p.string()).good()) return p.string();
  }
  return "";
}

static string backend_dir() {
#ifdef _WIN32
  return "";
#else
  Dl_info info;
  if (!dladdr((const void *)&backend_dir, &info) || !info.dli_fname) return "";
  string self = info.dli_fname;
  return self.substr(0, self.rfind('/') + 1) + "nova-lm";
#endif
}

// Shared, lazily loaded model. One process may host several schemas; the model is big
// (about 116 MB) so it is loaded once and shared.
struct LangModel {
  TreeLM lm;
  std::unordered_map<char32_t, int> vocab;
  int cls = 101, unk = 100;
  const void *owner = nullptr;

  int token(char32_t c) const {
    if (c >= U'A' && c <= U'Z') c += 32;  // BERT tokenizer lowercases
    auto it = vocab.find(c);
    return it == vocab.end() ? unk : it->second;
  }
};

static std::mutex g_mutex;
static std::shared_ptr<LangModel> g_model;
static std::atomic<bool> g_loading{false};
static string g_loaded_from;

static std::shared_ptr<LangModel> load_model(const string &path, int threads) {
  auto m = std::make_shared<LangModel>();
  if (!m->lm.load(path, threads, 2048, backend_dir())) return nullptr;
  const auto &toks = m->lm.tokens();
  for (int i = 0; i < (int)toks.size(); i++) {
    if (toks[i] == "[CLS]") m->cls = i;
    else if (toks[i] == "[UNK]") m->unk = i;
    else {
      auto s = decode_utf8(toks[i]);
      if (s.size() == 1) m->vocab.emplace(s[0], i);
    }
  }
  return m;
}

static std::shared_ptr<LangModel> get_model(const string &path, int threads) {
  std::lock_guard<std::mutex> lock(g_mutex);
  if (path.empty()) return g_model;
  if (g_loading) return g_model;
  if (g_model && g_loaded_from == path) return g_model;
  g_loading = true;
  g_loaded_from = path;
  // Load in the background: the first keystrokes pass through unchanged.
  std::thread([=]() {
    auto m = load_model(path, threads);
    std::lock_guard<std::mutex> lock(g_mutex);
    if (m) g_model = m;
    g_loading = false;
  }).detach();
  return g_model;
}

class WubiLmFilter : public rime::Filter {
 public:
  explicit WubiLmFilter(const rime::Ticket &ticket) : Filter(ticket) {
    rime::Config *config = engine_->schema() ? engine_->schema()->config() : nullptr;
    if (config) {
      config->GetBool("wubi_lm/enabled", &enabled_);
      config->GetString("wubi_lm/model", &model_file_);
      config->GetInt("wubi_lm/context", &context_chars_);
      config->GetInt("wubi_lm/threads", &threads_);
      config->GetInt("wubi_lm/min_sentences", &min_sentences_);
      config->GetInt("wubi_lm/max_sentences", &max_sentences_);
    }
    if (!model_file_.empty()) model_file_ = resolve(model_file_);
    if (ctx = engine_->context()) {
      commit_connection_ = ctx->commit_notifier().connect([this](rime::Context *c) {
        for (char32_t ch : decode_utf8(c->GetCommitText()))
          if (ch != U' ' && ch != U'\t' && ch != U'\n' && ch != U'\u3000') history_.push_back(ch);
        if (history_.size() > 256) history_.erase(0, history_.size() - 256);
      });
    }
  }

  ~WubiLmFilter() override { commit_connection_.disconnect(); }

  rime::an<rime::Translation> Apply(rime::an<rime::Translation> translation,
                                    rime::CandidateList *candidates) override {
    if (!enabled_) return translation;
    auto m = get_model(model_file_, threads_);
    if (!m) return translation;  // model not loaded yet: pass through

    rime::Context *ctx = engine_->context();
    if (!ctx) return translation;

    // Collect the head candidate plus whole-sentence candidates after it.
    auto head = rime::New<rime::FifoTranslation>();
    vector<rime::an<rime::Candidate>> taken;
    vector<u32string> sentences;
    for (int i = 0; !translation->exhausted() && i < max_sentences_; i++) {
      auto cand = translation->Peek();
      if (!cand) break;
      if (i > 0 && cand->type() != "sentence") break;
      taken.push_back(cand);
      sentences.push_back(decode_utf8(cand->text()));
      translation->Next();
    }
    if ((int)sentences.size() < min_sentences_) {
      for (const auto &c : taken) head->Append(c);
      return head + translation;
    }

    // Left context from committed text accumulated via the commit notifier.
    u32string context;
    {
      size_t from = history_.size() > (size_t)context_chars_ ? history_.size() - context_chars_ : 0;
      for (size_t i = from; i < history_.size(); i++) context.push_back(history_[i]);
    }

    // Score each sentence as p(sentence | context). The head candidate is usually a
    // single Wubi word (not a sentence); it does not take part in sentence ranking.
    vector<float> scores(taken.size(), 0.f);
    {
      std::lock_guard<std::mutex> lock(g_mutex);
      if (m->owner != this) {
        m->lm.truncate(0);
        m->owner = this;
      }
      // Seed [CLS] + context, then flush so the context node has a valid hidden state.
      int parent = m->lm.add(-1, m->cls);
      for (char32_t c : context) {
        if (parent < 0) break;
        parent = m->lm.add(parent, m->token(c));
      }
      m->lm.flush();
      int ctx_node = parent;

      // TreeLM::add() always appends a node; reuse across sentences via a prefix map,
      // exactly as nova_lm.cc does, so shared prefixes share computation and the tree
      // does not blow past its cap.
      std::unordered_map<u32string, int> prefixes;
      std::function<int(const u32string &)> node_for = [&](const u32string &prefix) -> int {
        if (prefix.empty()) return ctx_node;
        auto it = prefixes.find(prefix);
        if (it != prefixes.end()) return it->second;
        int parent = node_for(prefix.substr(0, prefix.size() - 1));
        if (parent < 0) return -1;
        int id = m->lm.add(parent, m->token(prefix.back()));
        if (id >= 0) prefixes.emplace(prefix, id);
        return id;
      };

      for (size_t i = 0; i < taken.size(); i++) {
        bool is_sentence = taken[i]->type() == "sentence";
        if (!is_sentence || ctx_node < 0) { scores[i] = -1e30f; continue; }
        const u32string &s = sentences[i];
        // Build all prefixes first, then flush once: logp() needs the parent node
        // to have a computed hidden state.
        u32string prefix;
        for (size_t k = 0; k < s.size(); k++) {
          prefix.push_back(s[k]);
          if (node_for(prefix) < 0) break;
        }
        m->lm.flush();
        float total = 0.f;
        prefix.clear();
        for (size_t k = 0; k < s.size(); k++) {
          int parent = node_for(prefix);  // context node for k==0, else previous prefix
          int tok = m->token(s[k]);
          if (parent < 0) break;
          float lp = m->lm.logp(parent, tok);
          // A character outside the vocabulary gets an inflated [UNK] probability;
          // cap it so a rare character cannot outrank a real homophone.
          if (tok == m->unk) lp = std::min(lp, kUnseen);
          total += lp;
          prefix.push_back(s[k]);
        }
        scores[i] = total / std::max<size_t>(1, s.size());  // length-normalized
      }
      // Keep the tree small for the next key.
      m->lm.truncate(context.size() + 2);
    }

    // Order candidates by score, stable for ties. The head (word candidate) stays first
    // only if it is not itself a sentence; otherwise it participates in ranking.
    vector<size_t> order(taken.size());
    std::iota(order.begin(), order.end(), 0);
    std::stable_sort(order.begin(), order.end(), [&](size_t a, size_t b) {
      return scores[a] > scores[b];
    });

    // The first candidate is what Space commits. If a full sentence won, put it first;
    // keep a non-sentence head (a single word) available right after it.
    bool head_is_sentence = !taken.empty() && taken[0]->type() == "sentence";
    size_t best = order[0];
    if (!head_is_sentence && best != 0) {
      // Replace the word head with the winning sentence, keep the word as next candidate.
      auto original = taken[0];
      auto winner = taken[best];
      head->Append(winner);
      head->Append(original);
      for (size_t idx : order)
        if (idx != 0 && idx != best) head->Append(taken[idx]);
    } else {
      for (size_t idx : order) head->Append(taken[idx]);
    }
    return head + translation;
  }

 private:
  static constexpr float kUnseen = -20.f;
  bool enabled_ = false;
  string model_file_ = "wubi_lm/gpt2.gguf";
  int context_chars_ = 30;
  int threads_ = 4;
  int min_sentences_ = 2;
  int max_sentences_ = 24;
  rime::Context *ctx = nullptr;
  u32string history_;
  rime::connection commit_connection_;
};

}  // namespace wubi_lm

static void rime_wubi_lm_initialize() {
  rime::Registry::instance().Register("wubi_lm_filter",
      new rime::Component<wubi_lm::WubiLmFilter>);
}

static void rime_wubi_lm_finalize() {}

RIME_REGISTER_MODULE(wubi_lm)
