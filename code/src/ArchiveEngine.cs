using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Threading;

namespace FolderSyncer
{
    internal sealed class ArchiveResult
    {
        public string Job = "";
        public int Downloaded;
        public long Bytes;
        public int Deleted;
        public int Duplicate;   // 本地已有同样内容，没重复写
        public int Errors;
        public int SkippedBig;
        public bool Aborted;
        public bool PolicySkipped;
        public TimeSpan Elapsed;
        public string Message = "";

        public bool Ok { get { return !Aborted && Errors == 0; } }

        public string Summary()
        {
            string s = string.Format(CultureInfo.InvariantCulture,
                "下载 {0} 个 / {1}（其中 {2} 个本地已有相同内容），删除服务器 {3} 个，错误 {4}，耗时 {5}" + (SkippedBig > 0 ? "，超限跳过 " + SkippedBig + " 个" : ""),
                Downloaded, Util.FormatBytes(Bytes), Duplicate, Deleted, Errors, Util.FormatSpan(Elapsed));
            if (Message.Length > 0) s += "（" + Message + "）";
            return s;
        }
    }

    /// <summary>
    /// 保存端：把服务器上的文件拉回本地归档，然后删掉服务器上的副本，并把路径记进清单。
    /// 服务器因此只占很少空间，只留清单，供上传端比对。
    /// </summary>
    internal sealed class ArchiveEngine
    {
        private readonly AppConfig _cfg;

        public ArchiveEngine(AppConfig cfg)
        {
            _cfg = cfg;
        }

        public ArchiveResult RunJob(JobConfig job, bool dryRun)
        {
            DateTime started = DateTime.Now;
            ArchiveResult res = new ArchiveResult();
            res.Job = job.Name;

            string localRoot = job.LocalDir;
            if (!Path.IsPathRooted(localRoot)) localRoot = Util.CombineLocal(_cfg.BaseDir, localRoot);

            string remoteRoot = Util.CombineRemote(_cfg.Server.RemoteRoot, job.RemoteDir);
            string manifestPath = Manifest.PathFor(_cfg, remoteRoot);
            string stamp = started.ToString("yyyyMMdd-HHmmss");

            Log.Info("[archive:" + job.Name + "] 开始：服务器 " + remoteRoot + " -> 本地 " + localRoot + (dryRun ? "（演练）" : ""));

            FtpClient ftp = new FtpClient(_cfg.Server);
            try
            {
                ftp.Connect();
                ftp.Login();
                Manifest manifest = Manifest.Load(ftp, manifestPath, _cfg.StateDirAbs);
                HashJournal journal = new HashJournal();
                RedoList redo = new RedoList();
                if (job.VerifyHash)
                {
                    journal = HashJournal.Load(ftp, HashJournal.PathFor(_cfg, remoteRoot), _cfg.StateDirAbs);
                    redo = RedoList.Load(ftp, RedoList.PathFor(_cfg, remoteRoot), _cfg.StateDirAbs);
                }

                Dictionary<string, RemoteEntry> remote = RemoteTree.Walk(ftp, remoteRoot, SkipMetaDirs(job));
                List<string> rels = new List<string>();
                foreach (KeyValuePair<string, RemoteEntry> kv in remote)
                    if (!kv.Value.IsDir) rels.Add(kv.Key);
                rels.Sort(StringComparer.OrdinalIgnoreCase);

                if (rels.Count == 0)
                {
                    res.Message = "服务器上没有待归档的文件";
                    Log.Info("[archive:" + job.Name + "] " + res.Message);
                    return res;
                }
                Log.Info("[archive:" + job.Name + "] 待归档文件 " + rels.Count + " 个 / " + Util.FormatBytes(TotalSize(remote, rels)));

                if (!dryRun) Directory.CreateDirectory(localRoot);

                object resLock = new object();
                bool parallel = !dryRun && _cfg.General.Parallel > 1 && rels.Count > 1;
                if (!parallel)
                {
                    foreach (string rel in rels)
                        ProcessOne(ftp, job, res, manifest, journal, redo, localRoot, remoteRoot, stamp, remote, resLock, rel, dryRun);
                }
                else
                {
                    int workers = Math.Min(_cfg.General.Parallel, rels.Count);
                    Log.Info("[archive:" + job.Name + "] 并发下载：" + workers + " 个文件同时进行");
                    int next = -1;
                    List<Thread> threads = new List<Thread>();
                    Exception workerError = null;
                    for (int w = 0; w < workers; w++)
                    {
                        Thread th = new Thread(delegate()
                        {
                            FtpClient wftp = new FtpClient(_cfg.Server);
                            try
                            {
                                wftp.Connect();
                                wftp.Login();
                                while (true)
                                {
                                    int i = Interlocked.Increment(ref next);
                                    if (i >= rels.Count) break;
                                    ProcessOne(wftp, job, res, manifest, journal, redo, localRoot, remoteRoot, stamp, remote, resLock, rels[i], false);
                                }
                            }
                            catch (Exception ex)
                            {
                                lock (resLock) { workerError = ex; }
                            }
                            finally
                            {
                                try { wftp.Dispose(); } catch { }
                            }
                        });
                        th.IsBackground = true;
                        threads.Add(th);
                        th.Start();
                    }
                    foreach (Thread th in threads) th.Join();
                    if (workerError != null) Log.Error("[archive:" + job.Name + "] 工作线程异常：" + workerError.Message);
                }

                if (!dryRun) manifest.Save(ftp, _cfg.StateDirAbs);
                if (!dryRun && job.VerifyHash && journal.Changed) journal.Save(ftp, _cfg.StateDirAbs);
                if (!dryRun && job.VerifyHash && redo.Changed) redo.Save(ftp, _cfg.StateDirAbs);
            }
            catch (FtpNoEncryptionException ex)
            {
                res.PolicySkipped = true;
                res.Message = "服务器未启用加密，按配置跳过";
                Log.Warn("[archive:" + job.Name + "] " + res.Message + "：" + ex.Message);
            }
            catch (Exception ex)
            {
                res.Errors++;
                res.Aborted = true;
                res.Message = ex.Message;
                Log.Error("[archive:" + job.Name + "] 中止：" + ex.GetType().Name + " " + ex.Message);
            }
            finally
            {
                try { ftp.Dispose(); } catch { }
            }

            res.Elapsed = DateTime.Now - started;
            Log.Info("[archive:" + job.Name + "] 结束：" + res.Summary());
            return res;
        }


        /// <summary>处理一个文件：下载 -> 校验 -> 删除服务器副本 -> 记清单（可被多个工作线程并发调用）</summary>
        private void ProcessOne(FtpClient ftp, JobConfig job, ArchiveResult res, Manifest manifest, HashJournal journal, RedoList redo,
                                string localRoot, string remoteRoot, string stamp, Dictionary<string, RemoteEntry> remote,
                                object resLock, string rel, bool dryRun)
        {
            RemoteEntry e = remote[rel];
            string target = Path.Combine(localRoot, rel.Replace('/', Path.DirectorySeparatorChar));
            string absRemote = Util.CombineRemote(remoteRoot, rel);

            if (dryRun)
            {
                lock (resLock) { res.Downloaded++; res.Bytes += e.Size; }
                Log.Info("[archive:" + job.Name + "] 演练-下载 " + rel + "（" + Util.FormatBytes(e.Size) + "）");
                return;
            }

            if (job.MaxFileMb > 0 && e.Size > (long)job.MaxFileMb * 1024L * 1024L)
            {
                lock (resLock) { res.SkippedBig++; }
                Log.Warn("[archive:" + job.Name + "] 跳过超限文件（保留在服务器上）：" + rel + "（" + Util.FormatBytes(e.Size) + "）");
                return;
            }

            string part = target + ".part";
            int maxAttempts = Math.Max(1, _cfg.General.MaxRetries);
            for (int attempt = 1; attempt <= maxAttempts; attempt++)
            {
                bool noRetry = false;
                try
                {
                    long n;
                    string gotHash = DownloadVerified(ftp, absRemote, part, e.Size, out n);

                    long expectSize;
                    string expectHash;
                    if (job.VerifyHash && journal.TryGet(rel, out expectSize, out expectHash) && expectHash.Length > 0 &&
                        !string.Equals(gotHash, expectHash, StringComparison.OrdinalIgnoreCase))
                    {
                        Log.Warn("[archive:" + job.Name + "] 哈希不符，重新下载一次：" + rel);
                        try { if (File.Exists(part)) File.Delete(part); } catch { }
                        gotHash = DownloadVerified(ftp, absRemote, part, e.Size, out n);

                        if (!string.Equals(gotHash, expectHash, StringComparison.OrdinalIgnoreCase))
                        {
                            int attempts = redo.Attempts(rel) + 1;
                            if (attempts >= 3)
                            {
                                redo.Remove(rel);
                                Log.Error("[archive:" + job.Name + "] " + rel + " 连续 " + attempts +
                                          " 次校验失败，停止自动重传，请检查网络或是否有程序在改动文件；服务器文件保留");
                            }
                            else
                            {
                                redo.Set(rel, expectHash, attempts);
                                Log.Warn("[archive:" + job.Name + "] " + rel + " 重下后哈希仍不符（第 " + attempts +
                                         " 次），已标记为需要重传，上传端下次会重传；服务器文件保留");
                            }
                            noRetry = true;
                            throw new IOException("哈希不符（重试一次仍不符）：上传端 " + expectHash + "，下载后 " + gotHash);
                        }
                        Log.Info("[archive:" + job.Name + "] 重新下载后哈希一致：" + rel);
                    }

                    bool duplicated = false;
                    if (File.Exists(target) && SameContent(target, part))
                    {
                        duplicated = true;
                        File.Delete(part);
                    }
                    else
                    {
                        if (File.Exists(target))
                        {
                            string backup = Path.Combine(localRoot, "_history", stamp, rel.Replace('/', Path.DirectorySeparatorChar));
                            Directory.CreateDirectory(Path.GetDirectoryName(backup));
                            if (File.Exists(backup)) File.Delete(backup);
                            File.Move(target, backup);
                        }
                        Directory.CreateDirectory(Path.GetDirectoryName(target));
                        if (File.Exists(target)) File.Delete(target);
                        File.Move(part, target);
                    }

                    ftp.DeleteFile(absRemote);
                    lock (resLock)
                    {
                        res.Deleted++;
                        res.Downloaded++;
                        res.Bytes += n;
                        if (duplicated) res.Duplicate++;
                    }
                    manifest.Add(rel, n, DateTime.UtcNow);
                    if (job.VerifyHash)
                    {
                        journal.Remove(rel);
                        redo.Remove(rel);
                    }
                    Log.Info("[archive:" + job.Name + "] 归档 " + rel + "（" + Util.FormatBytes(n) + "）" +
                             (duplicated ? "，本地已有相同内容" : ""));
                    return;
                }
                catch (Exception ex)
                {
                    try { if (File.Exists(part)) File.Delete(part); } catch { }
                    if (noRetry || attempt >= maxAttempts)
                    {
                        lock (resLock) { res.Errors++; }
                        Log.Error("[archive:" + job.Name + "] 归档失败（服务器文件保留）：" + rel + "：" + ex.Message);
                        try { ftp.Reconnect(); } catch { }
                        return;
                    }
                    Log.Warn("[archive:" + job.Name + "] 归档失败，重连后重试（第 " + attempt + "/" + maxAttempts + " 次）：" + rel + "：" + ex.Message);
                    Thread.Sleep(_cfg.General.RetryDelayMs);
                    try { ftp.Reconnect(); } catch { }
                }
            }
        }

        private static string DownloadVerified(FtpClient ftp, string absRemote, string part, long expectSize, out long got)
        {
            string hash;
            got = ftp.DownloadFile(absRemote, part, null, out hash);
            if (expectSize >= 0 && got != expectSize)
                throw new IOException("下载大小不符：期望 " + expectSize + "，实际 " + got);
            return hash;
        }

        private static long TotalSize(Dictionary<string, RemoteEntry> map, List<string> rels)
        {
            long sum = 0;
            foreach (string rel in rels)
            {
                RemoteEntry e = map[rel];
                if (e.Size > 0) sum += e.Size;
            }
            return sum;
        }

        private Predicate<string> SkipMetaDirs(JobConfig job)
        {
            string trash = job.TrashDir.Trim('/');
            string meta = _cfg.Server.ManifestDir.Trim('/');
            return delegate(string rel)
            {
                if (IsUnder(rel, trash) || IsUnder(rel, meta)) return true;
                return false;
            };
        }

        private static bool IsUnder(string rel, string prefix)
        {
            if (prefix.Length == 0) return false;
            if (rel.Equals(prefix, StringComparison.OrdinalIgnoreCase)) return true;
            return rel.StartsWith(prefix + "/", StringComparison.OrdinalIgnoreCase);
        }

        /// <summary>逐块比较两个文件内容是否一致（避免大文件一次性读入内存）。</summary>
        private static bool SameContent(string a, string b)
        {
            try
            {
                FileInfo fa = new FileInfo(a);
                FileInfo fb = new FileInfo(b);
                if (fa.Length != fb.Length) return false;
                using (FileStream sa = new FileStream(a, FileMode.Open, FileAccess.Read, FileShare.Read))
                using (FileStream sb = new FileStream(b, FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    byte[] ba = new byte[65536];
                    byte[] bb = new byte[65536];
                    while (true)
                    {
                        int na = sa.Read(ba, 0, ba.Length);
                        int nb = sb.Read(bb, 0, bb.Length);
                        if (na != nb) return false;
                        if (na <= 0) return true;
                        for (int i = 0; i < na; i++) if (ba[i] != bb[i]) return false;
                    }
                }
            }
            catch { return false; }
        }
    }
}