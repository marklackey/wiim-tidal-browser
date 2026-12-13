import Foundation
private import Python

/// Only JSON bytes cross this boundary. Keep all CPython access on the serial worker.
enum PythonCatalog {
    private static let worker = DispatchQueue(label: "org.wiimtidal.catalog", qos: .userInitiated)

    static func send(_ action: String, request: Data) async throws -> Data {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            worker.async {
                continuation.resume(with: Result {
                    try invoke(action, request: request, directory: storageDirectory())
                })
            }
        }
    }

    private static func storageDirectory() throws -> String {
        let files = FileManager.default
        let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
        var directory = support.appending(path: "TIDAL", directoryHint: .isDirectory)
        try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        return directory.path
    }

    private enum Failure: LocalizedError {
        case startup, request

        var errorDescription: String? {
            switch self {
            case .startup: return "The TIDAL catalog could not start."
            case .request: return "The TIDAL catalog could not complete this request."
            }
        }
    }

    // Swift initializes this once, even if initialization fails. CPython lives for the app lifetime.
    private static let ready: Bool = {
        guard let resources = Bundle.main.resourcePath else { return false }
        var preconfig = PyPreConfig()
        PyPreConfig_InitIsolatedConfig(&preconfig)
        preconfig.utf8_mode = 1
        guard PyStatus_Exception(Py_PreInitialize(&preconfig)) == 0 else { return false }

        var config = PyConfig()
        PyConfig_InitIsolatedConfig(&config)
        defer { PyConfig_Clear(&config) }
        config.module_search_paths_set = 1
        config.write_bytecode = 0
        config.site_import = 0
        let home = resources + "/python"
        let library = home + "/lib/python3.14"
        let status = withUnsafeMutablePointer(to: &config) { ptr in
            PyConfig_SetBytesString(ptr, &ptr.pointee.home, home)
        }
        guard PyStatus_Exception(status) == 0 else { return false }
        for path in [library, library + "/lib-dynload", resources + "/catalog", resources + "/catalog-packages"] {
            guard let wide = Py_DecodeLocale(path, nil) else { return false }
            defer { PyMem_RawFree(wide) }
            guard PyStatus_Exception(PyWideStringList_Append(&config.module_search_paths, wide)) == 0 else {
                return false
            }
        }
        guard PyStatus_Exception(Py_InitializeFromConfig(&config)) == 0 else { return false }
        PyEval_SaveThread()
        return true
    }()

    private static func invoke(_ action: String, request: Data, directory: String) throws -> Data {
        guard ready else { throw Failure.startup }
        // Dispatch may switch threads between calls. Release every owned reference before the GIL.
        let gil = PyGILState_Ensure()
        defer {
            PyErr_Clear()
            PyGILState_Release(gil)
        }
        guard let module = PyImport_ImportModule("catalog_bridge") else { throw Failure.request }
        defer { Py_DecRef(module) }
        guard let handle = PyObject_GetAttrString(module, "handle") else { throw Failure.request }
        defer { Py_DecRef(handle) }
        guard let name = PyUnicode_FromString(action) else { throw Failure.request }
        defer { Py_DecRef(name) }
        let payload = request.withUnsafeBytes { bytes in
            PyBytes_FromStringAndSize(bytes.baseAddress?.assumingMemoryBound(to: CChar.self), bytes.count)
        }
        guard let payload else { throw Failure.request }
        defer { Py_DecRef(payload) }
        guard let path = PyUnicode_FromString(directory) else { throw Failure.request }
        defer { Py_DecRef(path) }

        // Vectorcall borrows the arguments and returns a new reference.
        guard let result = PyObject_Vectorcall(handle, [name, payload, path], 3, nil) else { throw Failure.request }
        defer { Py_DecRef(result) }
        var bytes: UnsafeMutablePointer<CChar>?
        var count = 0
        guard PyBytes_AsStringAndSize(result, &bytes, &count) == 0, let bytes else { throw Failure.request }
        return Data(bytes: bytes, count: count)
    }
}
