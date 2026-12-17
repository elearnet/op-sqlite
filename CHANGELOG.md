# Change Log - @op-engineering/op-sqlite (Fork Fixes)

## 2026-12-17: Integrate `colliery-io/graphqlite` (`v1.0.0`, Opt-In)

- **Extension Packaging**: Added [scripts/build-graphqlite.sh](scripts/build-graphqlite.sh) using Bison `3.8.2` + Flex `2.6.4` to pre-compile `colliery-io/graphqlite` `v1.0.0` (77 C translation units compiled with `-DGRAPHQLITE_EXTENSION`, strictly without `-lsqlite3` or `-undefined dynamic_lookup`) into Apple `arm64`-only `ios/graphqlite.xcframework` (`macos-arm64`, `ios-arm64`, `ios-arm64-simulator`) and Android `android/src/main/libgraphqlite/<abi>/libgraphqlite.so` (`arm64-v8a`, `armeabi-v7a`, `x86`, `x86_64`).
- **Opt-In Loading Architecture (Option 2A)**: Because `sqlite3_graphqlite_init()` eagerly initializes graph tables (`nodes`, `edges`, etc.) and writes `PRAGMA user_version = 1`, `opsqlite_open()` is kept unmodified so existing databases are never mutated. Added opt-in loading hooks instead:
  - **C++ (`cpp/OPSqlite.{hpp,cpp}`, `cpp/OPBridge.{hpp,cpp}`, `cpp/OPDatabase.cpp`)**: `opsqlite::install(..., graphqlite_path)`, `opsqlite::_graphqlite_path`, `opsqlite::opsqlite_load_graphqlite(sqlite3 *db)`, JSI `db.loadGraphqlite()`, and `__OPSQLiteProxy.isGraphqlite()`.
  - **JS/TS (`src/types.ts`, `src/functions.ts`, `src/functions.web.ts`)**: `OpenOptions.graphqlite?: boolean`, `db.loadGraphqlite()`, and `isGraphqlite()`.
  - **Apple & Android Build Config (`op-sqlite.podspec`, `ios/OPSQLite.mm`, `android/build.gradle`, `android/CMakeLists.txt`, `android/cpp-adapter.cpp`)**: Enabled via `"graphqlite": true` in root `package.json`'s `"op-sqlite"` block (`OP_SQLITE_USE_GRAPHQLITE=1`).
- **Review Hardening**: Fixed Android `sqlite-vec` `v0.1.9` binary placement (`android/src/main/libsqlitevec/` + `scripts/build-sqlite-vec.sh`), made `db.loadGraphqlite()` idempotent per connection, guarded web `openAsync({ graphqlite: true })` to fail fast, and exported `OpenOptions` from `src/index.ts` and `src/index.web.ts`.

## 2026-12-17: Upstream Sync (`c7add8b`, SQLite `3.55.0`) + `sqlite-vec` `v0.1.9`

- **Upstream Baseline**: Synced to `OP-Engineering/op-sqlite` commit `c7add8b` (`SQLite 3.55.0`, TurboModule architecture) via shallow 2-commit snapshot sync (`git fetch --depth 1 upstream main`), preserving clean submodule history.
- **`sqlite-vec` Upgraded to `v0.1.9`**: Rebuilt iOS (`ios-arm64`, `ios-arm64_x86_64-simulator`) and tvOS (`tvos-arm64`, `tvos-arm64_x86_64-simulator`) slices from `asg017/sqlite-vec` `v0.1.9`, updated Android `jniLibs` (`arm64-v8a`, `armeabi-v7a`, `x86`, `x86_64`), and retained the `v0.1.9` `macos` slice in `ios/sqlitevec.xcframework`.
- **Re-Applied Fork Patchset**:
  - Multi-window `CallInvoker` & liveness isolation (`cpp/OPMacros.hpp`, `cpp/OPUtils.{hpp,cpp}`, `cpp/OPDatabase.{hpp,cpp}`, `cpp/OPSqlite.cpp`, `cpp/OPPreparedStatementHostObject.cpp`) — explicit capture per database, zero reads from `opsqlite::invoker` / `opsqlite::generation_alive` globals inside `promisify()` or `OPDatabase`.
  - Direct framework binary path resolution for macOS versioned `sqlitevec.framework` (`ios/OPSQLite.mm`).
  - Exported transitive public headers required by external C++ consumers (`op-sqlite.podspec`: `OPDumbHostObject.hpp`, `OPSmartHostObject.hpp`, `OPTypes.hpp`, `OPUtils.hpp`, `OPWorkerThread.hpp`).
  - Updated `scripts/build-sqlite-vec.sh` to use `curl -fL -o`, preserved monorepo `package.json` (`catalog:current`, `workspaces: ["example"]`, `prepare: "bob build"`, `typecheck: "tsc -p tsconfig.build.json --noEmit"`) + `codegenConfig.ios.modulesProvider`, normalized `.yarnrc.yml` -> `.yarnrc.yml.bak` & removed standalone `yarn.lock` for monorepo workspace resolution, added `/yarn.lock.bak` to `.gitignore`, and removed colliding `ios/OnLoad.mm`.

---

## Multi-Window / Multi-Instance Architecture Fix (macOS & Multi-Runtime Environments)

### 1. Bug Description, Root Cause & Solution

#### 1.1 The Bug
In a multi-window macOS desktop application (such as running multiple vault instances simultaneously, opening two windows, closing one, and switching tabs or executing queries in the remaining window, or executing background queries concurrently across windows), the application crashed with:

```text
error: com.facebook.react.runtime.JavaScript: EXC_BAD_ACCESS (code=1, address=0x...)
node_modules/react-native-macos/ReactCommon/jsi/jsi/jsi-inl.h:282
inline Value Function::call(Runtime& runtime, const Value* args, size_t count) const {
  return runtime.call(*this, Value::undefined(), args, count); // line 282
}
```

#### 1.2 Root Cause
Diagnostic runtime tracing revealed two fatal architectural flaws in `op-sqlite`:

1. **Global `CallInvoker` Overwrite (`opsqlite::invoker`)**:
   - `op-sqlite` stored `facebook::react::CallInvoker` as a single, process-wide global pointer: `std::shared_ptr<react::CallInvoker> invoker;` in `OPSqlite.cpp`.
   - When Window 1 (Vault 1) initialized, `opsqlite::install` set `opsqlite::invoker` to Window 1's invoker.
   - When Window 2 (Vault 2) initialized with an isolated React Native instance, `opsqlite::install` ran again and **overwrote `opsqlite::invoker` with Window 2's `CallInvoker`**.
   - Whenever Window 1 executed an asynchronous SQLite query (`execute`, `executeRaw`, `executeBatch`, etc.), the thread pool completed the query and invoked `opsqlite::invoker->invokeAsync(...)`.
   - Because `opsqlite::invoker` pointed to Window 2, Window 1's query callback was dispatched to **Window 2's JS thread and runtime**.
   - Window 2's `jsi::Runtime` then attempted to execute `resolve->call(rt, jsi_result)` using Window 1's `jsi::Function` handle (`resolve`).
   - Cross-runtime memory corruption occurred immediately (`matches=0`), causing `EXC_BAD_ACCESS`. If Window 2 was closed, Window 1's queries were dispatched into a destroyed runtime/invoker, causing an instant crash.

2. **Process-Wide Global Invalidation (`opsqlite::invalidate()`)**:
   - `opsqlite::invalidate()` was a parameterless function that globally closed all database handles and aborted thread pools across the entire application whenever *any* single window or React Native bridge was destroyed.
   - Closing Window 2 called `[OPSQLite invalidate]`, which destroyed active database connections and poisoned subsequent background tasks for Window 1.

#### 1.3 Solution
1. **Per-Window Invoker Isolation**:
   - Eliminated reliance on the global `opsqlite::invoker`.
   - Each `DBHostObject` and `PreparedStatementHostObject` now captures and stores its window's specific `std::shared_ptr<react::CallInvoker>` during instantiation.
   - All async query operations (`promisify`) and update hooks dispatch callbacks strictly via that database instance's own `CallInvoker`.

2. **Per-Database Atomic Cancellation (`is_invalidated`)**:
   - Added `std::shared_ptr<std::atomic<bool>> is_invalidated` to each `DBHostObject` and passed it down to `promisify`.
   - In `DBHostObject::invalidate()`, `is_invalidated->store(true)` is called atomically.
   - When a background query completes, if `is_invalidated->load()` is true, it aborts immediately, preventing closed database callbacks from dispatching into a tearing-down runtime.

3. **Selective Invalidation by Invoker**:
   - Replaced the global `std::vector<std::shared_ptr<DBHostObject>> dbs` with `std::unordered_map<facebook::react::CallInvoker*, std::vector<std::shared_ptr<DBHostObject>>> invoker_dbs_map` protected by `std::mutex dbs_mutex`.
   - `opsqlite::invalidate(const std::shared_ptr<react::CallInvoker> &invoker)` now selectively invalidates only the databases belonging to the closing bridge/window, leaving databases in all other open windows intact and active.

---

### 2. Edited Files, Fixing Codes & Explanations

---

#### 2.1 `ios/OPSQLite.mm`
* **File Path**: `libs/op-sqlite/ios/OPSQLite.mm`
* **Fixing Code**:
```objc
- (void)invalidate {
  // Pass this bridge's CallInvoker to selectively invalidate only the databases
  // associated with this specific window/runtime. In multi-window environments
  // (e.g. macOS multi-instances), this ensures closing one window does not invalidate
  // database connections or disrupt active queries in other running windows.
  opsqlite::invalidate(_bridge.jsCallInvoker);
}
```
* **Explanation**:
  - When an isolated React Native window/bridge closes, React Native triggers `- (void)invalidate`.
  - Previously, this called `opsqlite::invalidate()` without arguments, destroying all databases process-wide.
  - Now, it forwards `_bridge.jsCallInvoker`, so only this specific window's databases are torn down.

---

#### 2.2 `cpp/OPSqlite.hpp`
* **File Path**: `libs/op-sqlite/cpp/OPSqlite.hpp`
* **Fixing Code**:
```cpp
void invalidate(const std::shared_ptr<react::CallInvoker> &invoker = nullptr);
```
* **Explanation**:
  - Updated the signature of `invalidate` to accept an optional `CallInvoker` shared pointer.
  - If an invoker is provided, only databases associated with that invoker are invalidated. If `nullptr` is passed (e.g. app shutdown), all databases across all windows are invalidated.

---

#### 2.3 `cpp/OPSqlite.cpp`
* **File Path**: `libs/op-sqlite/cpp/OPSqlite.cpp`
* **Fixing Code**:
```cpp
// Map each CallInvoker (representing a separate JS window/runtime instance)
// to its vector of active DBHostObjects.
// This isolates databases per window so closing one window only tears down that window's
// database connections, leaving other active windows unaffected.
static std::mutex dbs_mutex;
static std::unordered_map<facebook::react::CallInvoker*, std::vector<std::shared_ptr<DBHostObject>>> invoker_dbs_map;

// Invalidate databases for a specific CallInvoker (when a single window/bridge is destroyed),
// or all databases across all windows if invoker_to_invalidate is null (e.g., process termination).
void invalidate(const std::shared_ptr<react::CallInvoker> &invoker_to_invalidate) {
  std::vector<std::shared_ptr<DBHostObject>> dbs_to_invalidate;
  {
    std::lock_guard<std::mutex> lock(dbs_mutex);
    if (invoker_to_invalidate != nullptr) {
      // Selectively remove only the DBs belonging to this closing window's CallInvoker
      auto it = invoker_dbs_map.find(invoker_to_invalidate.get());
      if (it != invoker_dbs_map.end()) {
        dbs_to_invalidate = std::move(it->second);
        invoker_dbs_map.erase(it);
      }
    } else {
      // Invalidate everything (e.g. app shutdown)
      for (auto &pair : invoker_dbs_map) {
        dbs_to_invalidate.insert(dbs_to_invalidate.end(), pair.second.begin(), pair.second.end());
      }
      invoker_dbs_map.clear();
      invalidated = true;
    }
  }

  // Invalidate the selected databases outside of the lock to prevent deadlocks
  for (const auto &db : dbs_to_invalidate) {
    db->invalidate();
  }
}

void install(jsi::Runtime &rt,
             const std::shared_ptr<react::CallInvoker> &_invoker,
             const char *base_path, const char *crsqlite_path,
             const char *sqlite_vec_path) {
  ...
  // Capture _invoker into the host function closure so that each DBHostObject created
  // by this window receives that window's specific CallInvoker and is registered in invoker_dbs_map.
  auto open = HFN(_invoker) {
    ...
    std::shared_ptr<DBHostObject> db = std::make_shared<DBHostObject>(
        rt, _invoker, path, name, path, _crsqlite_path, _sqlite_vec_path, encryption_key);
    {
      std::lock_guard<std::mutex> lock(dbs_mutex);
      invoker_dbs_map[_invoker.get()].emplace_back(db);
    }
    return jsi::Object::createFromHostObject(rt, db);
  });
```
* **Explanation**:
  - Replaced the single global `std::vector<std::shared_ptr<DBHostObject>> dbs` with `invoker_dbs_map` keyed by the raw pointer of `react::CallInvoker`.
  - When `open` is called from JS, `_invoker` captured in the closure is passed to `DBHostObject` and registered under `invoker_dbs_map[_invoker.get()]`.
  - In `invalidate()`, only the databases belonging to `invoker_to_invalidate.get()` are extracted and invalidated. The lock is released before invoking `db->invalidate()` to prevent deadlocks with background threads.

---

#### 2.4 `cpp/DBHostObject.h`
* **File Path**: `libs/op-sqlite/cpp/DBHostObject.h`
* **Fixing Code**:
```cpp
// Added member variables
std::shared_ptr<react::CallInvoker> invoker;
std::shared_ptr<std::atomic<bool>> is_invalidated;

// Updated constructors to accept invoker
DBHostObject(jsi::Runtime &rt,
             std::shared_ptr<react::CallInvoker> invoker,
             std::string &base_path, std::string &db_name,
             std::string &path, std::string &crsqlite_path,
             std::string &sqlite_vec_path, std::string &encryption_key);
```
* **Explanation**:
  - `invoker`: Retains the window's specific `CallInvoker` for the entire lifetime of this database connection.
  - `is_invalidated`: An atomic boolean flag shared between the `DBHostObject` and all active background tasks queued by it.

---

#### 2.5 `cpp/DBHostObject.cpp`
* **File Path**: `libs/op-sqlite/cpp/DBHostObject.cpp`
* **Fixing Code**:
```cpp
// Constructor initializes invoker and is_invalidated
DBHostObject::DBHostObject(...)
    : base_path(base_path), db_name(db_name), invoker(invoker),
      is_invalidated(std::make_shared<std::atomic<bool>>(false)) { ... }

// All async execution methods pass this instance's invoker and is_invalidated to promisify
function_map["execute"] = HFN(this) {
  ...
  return promisify(
      rt, invoker, is_invalidated, thread_pool,
      [this, query, params]() { ... },
      [](jsi::Runtime &rt, std::any prev) { ... });
};

// Prepared statements receive the DB's invoker and is_invalidated flag
function_map["prepareStatement"] = HFN(this) {
  ...
  return jsi::Object::createFromHostObject(
      rt, std::make_shared<PreparedStatementHostObject>(
              db, stmt, thread_pool, invoker, is_invalidated));
};

// Invalidation sets atomic flag
void DBHostObject::invalidate() {
  if (invalidated) {
    return;
  }
  invalidated = true;
  // Atomically notify any pending or in-flight background tasks for this DB to abort,
  // preventing callbacks from dispatching into a destroyed runtime/invoker.
  if (is_invalidated) {
    is_invalidated->store(true);
  }
  thread_pool->restartPool();
  ...
}

// Reactive queries and hooks invoke on this->invoker
void DBHostObject::on_commit() {
  invoker->invokeAsync([this](jsi::Runtime &rt) {
    commit_hook_callback->asObject(rt).asFunction(rt).call(rt);
  });
}
```
* **Explanation**:
  - `execute`, `executeRaw`, `executeWithHostObjects`, `executeBatch`, and `loadFile` now pass `invoker` and `is_invalidated` into `promisify`.
  - When creating prepared statements, the parent DB's `invoker` and `is_invalidated` are propagated so statements remain bound to the same window.
  - In `invalidate()`, setting `is_invalidated->store(true)` signals in-flight background thread pool tasks to abort before attempting to dispatch back to the JS thread.

---

#### 2.6 `cpp/PreparedStatementHostObject.h`
* **File Path**: `libs/op-sqlite/cpp/PreparedStatementHostObject.h`
* **Fixing Code**:
```cpp
class PreparedStatementHostObject : public jsi::HostObject {
public:
  PreparedStatementHostObject(sqlite3 *db, sqlite3_stmt *stmt,
                              std::shared_ptr<ThreadPool> thread_pool,
                              std::shared_ptr<react::CallInvoker> invoker,
                              std::shared_ptr<std::atomic<bool>> is_invalidated)
      : _db(db), _stmt(stmt), _thread_pool(thread_pool), _invoker(invoker),
        _is_invalidated(is_invalidated) {};

private:
  std::shared_ptr<ThreadPool> _thread_pool;
  std::shared_ptr<react::CallInvoker> _invoker;
  std::shared_ptr<std::atomic<bool>> _is_invalidated;
};
```
* **Explanation**:
  - Holds `_invoker` and `_is_invalidated` inherited from the parent `DBHostObject`.

---

#### 2.7 `cpp/PreparedStatementHostObject.cpp`
* **File Path**: `libs/op-sqlite/cpp/PreparedStatementHostObject.cpp`
* **Fixing Code**:
```cpp
if (name == "bind") {
  return HFN(this) {
    ...
    // Dispatches via the parent database's invoker and cancellation flag
    return promisify(
        rt, _invoker, _is_invalidated, _thread_pool,
        [this, params]() { ... },
        [](jsi::Runtime &rt, std::any result) { ... });
  };
}

if (name == "execute") {
  return HFN(this) {
    ...
    // Dispatches via the parent database's invoker and cancellation flag
    return promisify(
        rt, _invoker, _is_invalidated, _thread_pool,
        [this]() { ... },
        [](jsi::Runtime &rt, std::any result) { ... });
  };
}
```
* **Explanation**:
  - Prepared statement async `bind` and `execute` calls are now dispatched via `_invoker` with `_is_invalidated` checking, maintaining full runtime isolation.

---

#### 2.8 `cpp/utils.hpp`
* **File Path**: `libs/op-sqlite/cpp/utils.hpp`
* **Fixing Code**:
```cpp
jsi::Value
promisify(jsi::Runtime &rt,
          std::shared_ptr<react::CallInvoker> invoker,
          std::shared_ptr<std::atomic<bool>> is_invalidated,
          std::shared_ptr<ThreadPool> thread_pool,
          std::function<std::any()> lambda,
          std::function<jsi::Value(jsi::Runtime &rt, std::any result)>
              resolve_callback);
```
* **Explanation**:
  - Updated `promisify` signature to accept `invoker` and `is_invalidated`.

---

#### 2.9 `cpp/utils.cpp`
* **File Path**: `libs/op-sqlite/cpp/utils.cpp`
* **Fixing Code**:
```cpp
jsi::Value promisify(
    jsi::Runtime &rt, std::shared_ptr<react::CallInvoker> invoker,
    std::shared_ptr<std::atomic<bool>> is_invalidated,
    std::shared_ptr<ThreadPool> thread_pool,
    std::function<std::any()> lambda,
    std::function<jsi::Value(jsi::Runtime &rt, std::any)>
        resolve_callback) {
  auto promise_constructor = rt.global().getPropertyAsFunction(rt, "Promise");

  auto executor = jsi::Function::createFromHostFunction(
      rt, jsi::PropNameID::forAscii(rt, ""), 0,
      [lambda = std::move(lambda),
       resolve_callback = std::move(resolve_callback),
       thread_pool, invoker, is_invalidated](
          jsi::Runtime &rt, const jsi::Value &that, const jsi::Value *args,
          size_t count) -> jsi::Value {
        auto resolve = std::make_shared<jsi::Value>(rt, args[0]);
        auto reject = std::make_shared<jsi::Value>(rt, args[1]);

        auto task = [lambda = lambda, thread_pool,
                     resolve_callback = resolve_callback,
                     resolve = std::move(resolve), reject = std::move(reject),
                     invoker, is_invalidated]() {
          try {
            std::any result = lambda();

            // Check if this database connection was closed/invalidated while the query was running.
            // If invalidated, abort immediately to prevent calling into a dead or invalidated runtime.
            if (is_invalidated && is_invalidated->load()) {
              return;
            }

            if (!invoker) {
              return;
            }

            // Dispatch resolution exclusively via this database instance's specific CallInvoker.
            // This prevents cross-runtime dispatch where one window's query completes on another
            // window's JS thread, avoiding EXC_BAD_ACCESS during resolve->call().
            invoker->invokeAsync(
                [result = std::move(result), resolve = resolve,
                 resolve_callback = resolve_callback](jsi::Runtime &rt) {
                  auto jsi_result = resolve_callback(rt, result);
                  resolve->asObject(rt).asFunction(rt).call(rt, jsi_result);
                });
          } catch (std::runtime_error &e) {
            auto what = e.what();
            if ((is_invalidated && is_invalidated->load()) || !invoker) {
              return;
            }
            invoker->invokeAsync(
                [what = std::string(what), reject = reject](jsi::Runtime &rt) {
                  auto errorCtr = rt.global().getPropertyAsFunction(rt, "Error");
                  auto error = errorCtr.callAsConstructor(
                      rt, jsi::String::createFromAscii(rt, what));
                  reject->asObject(rt).asFunction(rt).call(rt, error);
                });
          } catch (std::exception &exc) {
            auto what = exc.what();
            if ((is_invalidated && is_invalidated->load()) || !invoker) {
              return;
            }
            invoker->invokeAsync(
                [what = std::string(what), reject = reject](jsi::Runtime &rt) {
                  auto errorCtr = rt.global().getPropertyAsFunction(rt, "Error");
                  auto error = errorCtr.callAsConstructor(
                      rt, jsi::String::createFromAscii(rt, what));
                  reject->asObject(rt).asFunction(rt).call(rt, error);
                });
          }
        };

        thread_pool->queueWork(task);

        return jsi::Value(nullptr);
      });

  auto promise = promise_constructor.callAsConstructor(rt, executor);
  return promise;
}
```
* **Explanation**:
  - `executor` is instantiated via `jsi::Function::createFromHostFunction` directly, allowing clean capture of all 5 required parameters (`lambda`, `resolve_callback`, `thread_pool`, `invoker`, `is_invalidated`).
  - When the background thread finishes `lambda()`, it checks `is_invalidated->load()`. If the database was invalidated/closed, it exits without calling `invokeAsync`.
  - Dispatches exclusively through the provided `invoker->invokeAsync(...)`, ensuring the callback arrives back on the exact JS runtime thread that created the promise.
  - Exceptions in the background task are similarly caught, checked against `is_invalidated`, and dispatched safely via `invoker->invokeAsync` to call `reject`.