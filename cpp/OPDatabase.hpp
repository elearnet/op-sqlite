#pragma once

#include "OPTypes.hpp"
#include "OPWorkerThread.hpp"
#include <ReactCommon/CallInvoker.h>
#include <jsi/jsi.h>
#include <set>
#ifdef OP_SQLITE_USE_LIBSQL
#include "libsql/OPLibsqlBridge.hpp"
#else
#ifdef __ANDROID__
#include "sqlite3.h"
#else
#include <sqlite3.h>
#endif
#endif
#include <memory>
#include <vector>

namespace opsqlite {

namespace jsi = facebook::jsi;
namespace react = facebook::react;

struct PendingReactiveInvocation {
  std::string db_name;
  std::string table;
  std::string rowid;
};

struct TableRowDiscriminator {
  std::string table;
  std::vector<int> ids;
};

struct ReactiveQuery {
#ifndef OP_SQLITE_USE_LIBSQL
  sqlite3_stmt *stmt;
#endif
  std::vector<TableRowDiscriminator> discriminators;
  std::shared_ptr<jsi::Value> callback;
};

class JSI_EXPORT OPDatabase : public jsi::NativeState,
                              public std::enable_shared_from_this<OPDatabase> {
public:
  // Normal constructor shared between all backends
  OPDatabase(jsi::Runtime &rt, jsi::Object &js_object, std::string &base_path,
             std::string &db_name, std::string &path, bool readOnly,
             bool failOnCreate, std::string &encryption_key,
             std::shared_ptr<react::CallInvoker> invoker,
             std::shared_ptr<std::atomic<bool>> alive);

#ifdef OP_SQLITE_USE_LIBSQL
  // Constructor for remoteOpen, purely for remote databases
  OPDatabase(jsi::Runtime &rt, jsi::Object &js_object, std::string &url,
             std::string &auth_token,
             std::shared_ptr<react::CallInvoker> invoker,
             std::shared_ptr<std::atomic<bool>> alive);

  // Constructor for a local database with remote sync
  OPDatabase(jsi::Runtime &rt, jsi::Object &js_object, std::string &db_name,
             std::string &path, std::string &url, std::string &auth_token,
             int sync_interval, bool offline, std::string &encryption_key,
             std::string &remote_encryption_key,
             std::shared_ptr<react::CallInvoker> invoker,
             std::shared_ptr<std::atomic<bool>> alive);
#elif defined(OP_SQLITE_USE_TURSO)
  // Constructor for remoteOpen, purely for remote databases
  OPDatabase(jsi::Runtime &rt, jsi::Object &js_object, std::string &url,
             std::string &auth_token, std::string &base_path,
             std::shared_ptr<react::CallInvoker> invoker,
             std::shared_ptr<std::atomic<bool>> alive);

  // Constructor for a local database with remote sync
  OPDatabase(jsi::Runtime &rt, jsi::Object &js_object, std::string &db_name,
             std::string &path, std::string &url, std::string &auth_token,
             std::string &remote_encryption_key,
             std::shared_ptr<react::CallInvoker> invoker,
             std::shared_ptr<std::atomic<bool>> alive);
#endif

  const std::shared_ptr<react::CallInvoker> &get_invoker() const {
    return invoker;
  }
  const std::shared_ptr<std::atomic<bool>> &get_alive() const {
    return alive;
  }

  void on_update(const std::string &table, const std::string &operation,
                 long long row_id);
  void on_commit();
  void on_rollback();
  void invalidate();
  // True once close(), delete() or invalidate() ran. Prepared statements check
  // it before touching the connection handle they were created from.
  bool is_closed() const { return invalidated; }
  ~OPDatabase() override;

private:
  std::set<std::shared_ptr<ReactiveQuery>> pending_reactive_queries;
  void sync_update_hook_registration();
  void release_hooks();
  void throw_if_closed(const char *function_name) const;
  void create_jsi_functions(jsi::Runtime &rt, jsi::Object &js_object);
  void
  flush_pending_reactive_queries(const std::shared_ptr<jsi::Value> &resolve);

  std::string base_path;
  // Bound explicitly at construction from the owning JS runtime/window,
  // never read from process-wide globals (fixes multi-window macOS).
  std::shared_ptr<react::CallInvoker> invoker;
  std::shared_ptr<std::atomic<bool>> alive;
  std::shared_ptr<WorkerThread> worker_thread;
  std::string db_name;
  std::string delete_db_name;
  std::shared_ptr<jsi::Value> update_hook_callback;
  std::shared_ptr<jsi::Value> commit_hook_callback;
  std::shared_ptr<jsi::Value> rollback_hook_callback;
  std::vector<std::shared_ptr<ReactiveQuery>> reactive_queries;
  std::vector<PendingReactiveInvocation> pending_reactive_invocations;
  bool is_update_hook_registered = false;
  bool invalidated = false;
  bool graphqlite_loaded = false;
#ifdef OP_SQLITE_USE_LIBSQL
  DB db;
#else
  sqlite3 *db;
#endif
};

} // namespace opsqlite
