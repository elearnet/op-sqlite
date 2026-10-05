#include "OPSqlite.hpp"
#include "DBHostObject.h"
#include "DumbHostObject.h"
#include "OPThreadPool.h"
#ifdef OP_SQLITE_USE_LIBSQL
#include "libsql/bridge.hpp"
#else
#include "bridge.h"
#endif
#include "logs.h"
#include "macros.hpp"
#include "utils.hpp"
#include <iostream>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

namespace opsqlite {

namespace jsi = facebook::jsi;
namespace react = facebook::react;

std::string _base_path;
std::string _crsqlite_path;
std::string _sqlite_vec_path;
bool invalidated = false;
std::shared_ptr<react::CallInvoker> invoker = nullptr;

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

  _base_path = std::string(base_path);
  _crsqlite_path = std::string(crsqlite_path);
  _sqlite_vec_path = std::string(sqlite_vec_path);
  opsqlite::invoker = _invoker;

  // Capture _invoker into the host function closure so that each DBHostObject created
  // by this window receives that window's specific CallInvoker and is registered in invoker_dbs_map.
  auto open = HFN(_invoker) {
    jsi::Object options = args[0].asObject(rt);
    std::string name = options.getProperty(rt, "name").asString(rt).utf8(rt);
    std::string path = std::string(_base_path);
    std::string location;
    std::string encryption_key;

    if (options.hasProperty(rt, "location")) {
      location = options.getProperty(rt, "location").asString(rt).utf8(rt);
    }

    if (options.hasProperty(rt, "encryptionKey")) {
      encryption_key =
          options.getProperty(rt, "encryptionKey").asString(rt).utf8(rt);
    }

    if (!location.empty()) {
      if (location == ":memory:") {
        path = ":memory:";
      } else if (location.rfind('/', 0) == 0) {
        path = location;
      } else {
        path = path + "/" + location;
      }
    }

    std::shared_ptr<DBHostObject> db = std::make_shared<DBHostObject>(
        rt, _invoker, path, name, path, _crsqlite_path, _sqlite_vec_path, encryption_key);
    {
      std::lock_guard<std::mutex> lock(dbs_mutex);
      invoker_dbs_map[_invoker.get()].emplace_back(db);
    }
    return jsi::Object::createFromHostObject(rt, db);
  });

  auto is_sqlcipher = HFN(=) {
#ifdef OP_SQLITE_USE_SQLCIPHER
    return true;
#else
    return false;
#endif
  });

  auto is_ios_embedded = HFN(=) {
#ifdef OP_SQLITE_USE_PHONE_VERSION
    return true;
#else
    return false;
#endif
  });

  auto is_libsql = HFN(=) {
#ifdef OP_SQLITE_USE_LIBSQL
    return true;
#else
    return false;
#endif
  });

#ifdef OP_SQLITE_USE_LIBSQL
  auto open_remote = HFN(_invoker) {
    jsi::Object options = args[0].asObject(rt);

    std::string url = options.getProperty(rt, "url").asString(rt).utf8(rt);

    std::string auth_token =
        options.getProperty(rt, "authToken").asString(rt).utf8(rt);

    std::shared_ptr<DBHostObject> db =
        std::make_shared<DBHostObject>(rt, _invoker, url, auth_token);

    {
      std::lock_guard<std::mutex> lock(dbs_mutex);
      invoker_dbs_map[_invoker.get()].emplace_back(db);
    }

    return jsi::Object::createFromHostObject(rt, db);
  });

  auto open_sync = HFN(_invoker) {
    jsi::Object options = args[0].asObject(rt);
    std::string name = options.getProperty(rt, "name").asString(rt).utf8(rt);
    std::string path = std::string(_base_path);
    std::string url = options.getProperty(rt, "url").asString(rt).utf8(rt);
    std::string auth_token =
        options.getProperty(rt, "authToken").asString(rt).utf8(rt);

    int sync_interval = 0;
    if (options.hasProperty(rt, "libsqlSyncInterval")) {
      sync_interval = static_cast<int>(
          options.getProperty(rt, "libsqlSyncInterval").asNumber());
    }

    bool offline = false;
    if (options.hasProperty(rt, "libsqlOffline")) {
      offline = options.getProperty(rt, "libsqlOffline").asBool();
    }

    std::string encryption_key;
    if (options.hasProperty(rt, "encryptionKey")) {
      encryption_key =
          options.getProperty(rt, "encryptionKey").asString(rt).utf8(rt);
    }

    std::string remote_encryption_key;
    if (options.hasProperty(rt, "remoteEncryptionKey")) {
      remote_encryption_key =
          options.getProperty(rt, "remoteEncryptionKey").asString(rt).utf8(rt);
    }

    std::string location;
    if (options.hasProperty(rt, "location")) {
      location = options.getProperty(rt, "location").asString(rt).utf8(rt);
    }
    if (!location.empty()) {
      if (location == ":memory:") {
        path = ":memory:";
      } else if (location.rfind('/', 0) == 0) {
        path = location;
      } else {
        path = path + "/" + location;
      }
    }

    std::shared_ptr<DBHostObject> db = std::make_shared<DBHostObject>(
        rt, _invoker, name, path, url, auth_token, sync_interval, offline, encryption_key,
        remote_encryption_key);
    {
      std::lock_guard<std::mutex> lock(dbs_mutex);
      invoker_dbs_map[_invoker.get()].emplace_back(db);
    }
    return jsi::Object::createFromHostObject(rt, db);
  });
#endif

  jsi::Object module = jsi::Object(rt);
  module.setProperty(rt, "open", std::move(open));
  module.setProperty(rt, "isSQLCipher", std::move(is_sqlcipher));
  module.setProperty(rt, "isLibsql", std::move(is_libsql));
  module.setProperty(rt, "isIOSEmbedded", std::move(is_ios_embedded));
#ifdef OP_SQLITE_USE_LIBSQL
  module.setProperty(rt, "openRemote", std::move(open_remote));
  module.setProperty(rt, "openSync", std::move(open_sync));
#endif

  rt.global().setProperty(rt, "__OPSQLiteProxy", std::move(module));
}

void expoUpdatesWorkaround(const char *base_path) {
#ifdef OP_SQLITE_USE_LIBSQL
  std::string path = std::string(base_path);
  // Open a DB before anything else so that expo-updates does not mess up the
  // configuration
  opsqlite_libsql_open("__dummy", path, "");
#endif
}

} // namespace opsqlite
