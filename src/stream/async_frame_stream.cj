package audio4cj.stream

import audio4cj.core.*
import audio4cj.pcm.AudioBuffer
import std.collection.*
import std.collection.concurrent.*
import std.sync.*

/* ============================================================================
 * AsyncFrameStream —— 后台解码 + 有界队列背压（开发文档 §10 M5）
 *
 * 【要解决的问题】
 *   `FrameStream.next()` 是**同步拉取**：调用时才解码。它天然具备
 *   「不调用就不解码」的节流，但**解码与消费无法并行** —— 当消费侧较慢
 *   （写磁盘、滤波、重采样、播放）时，多核完全用不上。
 *
 *   本类在后台线程解码，经**有界阻塞队列**把数据交给消费者线程，
 *   使解码与消费并行；队列满时生产者阻塞在入队处，这就是**背压**，
 *   它同时把内存占用封顶在「队列容量 × 单块大小」。
 *
 * 【三条不变式】
 *   1. 内存有界：任何时刻每份消费者队列中最多 capacity 块；生产者无法超前解码。
 *   2. 结束语义与 FrameStream 一致：`next()` 返回 None **只表示流结束**
 *      （含被取消），错误一律抛 Audio4CjException。
 *   3. 必须汇合：`close()` 会等待后台线程真正退出 —— 仓颉的主线程退出会
 *      杀死未完成的子线程，不汇合会导致解码被静默截断。
 *
 * 【为什么用「哨兵」表示结束】
 *   队列元素类型为 `?AudioBuffer`：生产者遇到源流结束（next() 返回 None）
 *   时向**每一份消费者队列**投入一个 `None` 作为终止标记；消费者取到它即知
 *   流已结束。这样消费者无需额外轮询标志位，语义与 FrameStream 完全对齐。
 *
 * 【多消费者（广播扇出，2026-12 新增）】
 *   一份解码结果可以同时交给多个消费者（例如「一边写文件一边算电平表」）。
 *   语义是**广播**而非分工：每个 `StreamFollower` 收到**同一份**块序列。
 *
 *   - 每份消费者有**自己的**有界队列（`subscribe(queueCapacity!)`）；
 *   - 生产者逐块入队到**所有**仍活跃的队列；某一队列满时生产者阻塞在它上面
 *     ⇒ **最慢的消费者决定整体节奏**（背压不会被快的消费者绕过）；
 *   - 消费者 `close()` 后其队列被标记为「已放弃」，生产者不再为它等待；
 *     全部消费者都放弃时生产者立即退出（不会空转解码）；
 *   - 块对象在消费者之间**共享**，因此约定：**调用方不得原地修改 AudioBuffer
 *     的样本数组**（只读消费）。需要修改时请先拷贝。
 *
 *   主消费者仍是 `next()`（由 `start` 创建的那一份，保持单消费者 API 兼容）；
 *   其余消费者通过 `subscribe()` 获得 `StreamFollower`。
 *
 * 【暂停/恢复（2026-12 新增）】
 *   `pause()` 让生产者在**下一次解码之前**停住；`resume()` 继续。
 *   注意粒度：暂停不会回溯，已在队列中的块仍可被消费者取走，生产者最多已在
 *   `_source.next()` / 入队里有一块在途。`close()` 期间暂停会被自动解除（关闭
 *   优先级更高），因此「暂停中关闭」不会死锁。
 *
 * 【线程安全】
 *   - 队列、原子标志、消费者列表（`Mutex` 保护）是跨线程共享状态，安全；
 *   - 内部的 FrameStream **只被后台线程访问**（消费者只接触各自队列），
 *     因此不违反「FrameStream 非线程安全、单实例单线程」的既有契约。
 * ========================================================================== */

/// 默认队列容量（块数）。8 块在立体声下约占 1 MB 量级。
private let DEFAULT_QUEUE_CAPACITY: Int64 = 8

/// 阻塞操作的单次超时（毫秒）。
///
/// 生产者的入队与消费者的出队都使用**带超时的重载**而非无限阻塞：
/// 超时后检查取消/关闭标志，从而使 `close()` 不会死等 ——
/// 若用无限阻塞，消费者停止消费时生产者会永远卡在入队处。
private let WAIT_TIMEOUT_MS: Int64 = 100

/// 暂停期间生产者轮询的间隔（毫秒）。
private let PAUSE_POLL_MS: Int64 = 5

/// 一份消费者在扇出中的槽位：自己的队列 + 「已放弃」标记。
///
/// 槽位**只增不删**（放弃后留在列表里被跳过）：删除会让「正在投递的槽位」与
/// 列表并发修改搅在一起，而消费者的数量级是个位数，留着更简单也更安全。
internal class FanoutSlot {
    let queue: ArrayBlockingQueue<?AudioBuffer>
    let abandoned: AtomicBool = AtomicBool(false)

    init(capacity: Int64) {
        this.queue = ArrayBlockingQueue<?AudioBuffer>(capacity)
    }
}

/// 广播扇出中的**非主**消费者视图（由 `AsyncFrameStream.subscribe()` 创建）。
///
/// 与主消费者一样：`next()` 取块、None 表示结束、关闭后抛异常、`close()` 幂等。
/// 关闭本消费者**不影响**其它消费者与后台解码。
public class StreamFollower <: Resource {
    private let _owner: AsyncFrameStream
    private let _slot: FanoutSlot
    private let _closed = AtomicBool(false)
    private let _ended = AtomicBool(false)

    init(owner: AsyncFrameStream, slot: FanoutSlot) {
        this._owner = owner
        this._slot = slot
    }

    /// 取下一条分块。None **严格且仅表示**流已结束（含主消费者关闭/取消）。
    public func next(): ?AudioBuffer {
        if (_closed.load()) {
            throw ClosedResourceException("对已关闭的 StreamFollower 执行操作")
        }
        _owner.followerNext(_slot, _ended)
    }

    /// 是否已到达流末尾。
    public func isEnded(): Bool {
        _ended.load()
    }

    /// 是否已关闭。
    public func isClosed(): Bool {
        _closed.load()
    }

    /// 关闭本消费者：标记队列放弃，并让生产者不必再为本消费者等待。
    public func close(): Unit {
        if (_closed.load()) {
            return
        }
        _closed.store(true)
        _slot.abandoned.store(true)
    }
}

/// 异步流式读取器：在后台线程解码，经有界队列交付。
public class AsyncFrameStream <: Resource {
    private let _source: FrameStream

    /// 主消费者队列（`next()` 使用）。
    private let _primary: FanoutSlot

    /// 附加消费者槽位（不含主消费者）；`_lock` 保护。
    private var _slots: ArrayList<FanoutSlot> = ArrayList<FanoutSlot>()
    private let _lock = Mutex()

    /// 已关闭标志（跨线程可见，故用原子类型）。
    private let _closedFlag = AtomicBool(false)

    /// 是否已到达流末尾（由主消费者线程写入）。
    private let _endedFlag = AtomicBool(false)

    /// 暂停标志：生产者在每次解码前检查。
    private let _pausedFlag = AtomicBool(false)

    /// 后台解码线程句柄；close() 时用它强制汇合。
    private var _worker: ?Future<Unit> = None

    /// 后台线程的失败记录（无则 None）。
    ///
    /// 后台线程一旦抛异常就会消亡；若把异常只留在那个线程里，消费者会永远
    /// 等不到结束哨兵而挂死。故这里把异常**记住**，由 next() 在取到哨兵
    /// （或队列已空转超时）时抛给消费者，使「None 严格且仅表示流结束、
    /// 错误一律抛异常」的契约在异步路径同样成立。
    private let _failure = AtomicOptionReference<Audio4CjException>(None)

    /// 仅供静态工厂使用。
    protected init(source: FrameStream, queueCapacity: Int64) {
        this._source = source
        this._primary = FanoutSlot(queueCapacity)
    }

    /// 创建并**立即开始**后台解码。
    ///
    /// - `source`：由 `AudioFile.stream()` 获得的同步流（其所有权转交本对象）
    /// - `queueCapacity`：主消费者队列容量（块数），即「允许生产者超前解码多少块」，
    ///   也就是内存上限。必须为正。
    ///
    /// 说明：此处采用「静态工厂 + 两阶段启动」而非在构造函数里启动线程 ——
    /// 构造期间 `this` 尚未完成初始化，此时把 `this` 交给另一个线程存在隐患。
    public static func start(source: FrameStream, queueCapacity!: Int64 = DEFAULT_QUEUE_CAPACITY): AsyncFrameStream {
        if (queueCapacity <= 0) {
            throw Audio4CjException("队列容量必须为正数（当前 ${queueCapacity}）")
        }

        let s = AsyncFrameStream(source, queueCapacity)
        s.begin()
        s
    }

    // ------------------------------------------------------------------
    // 消费者接口
    // ------------------------------------------------------------------

    /// 另建一个消费者（广播扇出），返回其视图。
    ///
    /// 每个消费者收到**完整**的块序列（同一份 AudioBuffer，共享只读）。
    /// 消费者越慢，生产者越早被它拖住（该消费者队列满即阻塞）—— 这是有意的：
    /// 否则快消费者会把内存一路拉高。
    ///
    /// - `queueCapacity`：本消费者队列容量（块数），必须为正。
    public func subscribe(queueCapacity!: Int64 = DEFAULT_QUEUE_CAPACITY): StreamFollower {
        if (queueCapacity <= 0) {
            throw Audio4CjException("队列容量必须为正数（当前 ${queueCapacity}）")
        }
        if (_closedFlag.load()) {
            throw ClosedResourceException("对已关闭的 AsyncFrameStream 执行操作")
        }

        let slot = FanoutSlot(queueCapacity)
        _lock.lock()
        _slots.add(slot)
        _lock.unlock()

        // 已在关闭/结束之后订阅：立刻给出终止信号，避免新消费者永久阻塞。
        if (_endedFlag.load() || _closedFlag.load()) {
            slot.abandoned.store(true)
            slot.queue.add(None)
        }
        StreamFollower(this, slot)
    }

    /// 取下一条分块。None **严格且仅表示**流已结束（含被取消）。
    ///
    /// 阻塞直到有数据可取。若已关闭则抛异常（与 FrameStream 一致）。
    public func next(): ?AudioBuffer {
        if (_closedFlag.load()) {
            throw ClosedResourceException("对已关闭的 AsyncFrameStream 执行操作")
        }

        // 结束后短路：与同步 FrameStream 一致（其 _ended 后再调 next() 直接
        // 返回 None，见 frame_stream.cj）。否则消费者取到哨兵后若再调 next()，
        // 会陷入「队列空 → remove 超时 → 无异常 → 继续等」的无限旋转（历史缺陷：
        // 流结束后 next() 挂死）。
        if (_endedFlag.load()) {
            return None
        }

        // 注意：此处不使用 `while (true) { ... return ... }` 形式 ——
        // 仓颉将 while 视为 Unit 表达式，编译器不会因「循环内必然 return」
        // 而认定函数不会落到末尾，会报类型不匹配。故用显式状态变量。
        var result: ?AudioBuffer = None
        var finished = false

        while (!finished) {
            match (_primary.queue.remove(Duration.millisecond * WAIT_TIMEOUT_MS)) {
                case Some(item) => match (item) {
                    case Some(buf) =>
                        result = buf
                        finished = true
                    case None =>
                        // 取到结束哨兵：若后台线程失败过，此处必须抛出该异常
                        // 而非返回 None —— None 严格且仅表示流已结束。
                        failIfPending()
                        _endedFlag.store(true)
                        _primary.abandoned.store(true)
                        finished = true
                }
                case None =>
                    // 超时：可能是源流较长，也可能是已被取消 / 后台线程已失败 ——
                    // 后两者需要主动退出，否则消费者会在此永久等待一个永远不会
                    // 到来的哨兵（历史缺陷：坏文件使 next() 挂死）。
                    if (_primary.queue.size == 0) {
                        failIfPending()
                    }
                    if (_source.isCancelled() && _primary.queue.size == 0) {
                        _endedFlag.store(true)
                        _primary.abandoned.store(true)
                        finished = true
                    }
            }
        }

        result
    }

    /// 是否已到达流末尾。
    public func isEnded(): Bool {
        _endedFlag.load()
    }

    /// 是否已关闭。
    public func isClosed(): Bool {
        _closedFlag.load()
    }

    /// 暂停后台解码：生产者在**下一次解码之前**停住，直到 `resume()` 或 `close()`。
    ///
    /// - 已在队列中的块**仍可被取走**（暂停不回溯、不清队列）；
    /// - 若生产者正阻塞在入队处（某消费者队列满），暂停要等那次入队完成才生效；
    /// - 幂等；已关闭时无效果。
    public func pause(): Unit {
        _pausedFlag.store(true)
    }

    /// 恢复后台解码（幂等）。
    public func resume(): Unit {
        _pausedFlag.store(false)
    }

    /// 是否处于暂停状态。
    public func isPaused(): Bool {
        _pausedFlag.load()
    }

    /// 当前活跃消费者数（含主消费者与已订阅但未放弃的跟随者）。
    public func consumerCount(): Int64 {
        var n: Int64 = if (_primary.abandoned.load()) {
            0
        } else {
            1
        }
        let snap = snapshotSlots()
        for (slot in snap) {
            if (!slot.abandoned.load()) {
                n = n + 1
            }
        }
        n
    }

    /// 关闭：请求源流取消、**等待后台线程退出**、关闭源流（幂等）。
    ///
    /// 顺序很重要：
    ///   1. 置关闭标志 —— 让后台线程在下次超时时主动退出（同时解除暂停）；
    ///   2. 取消源流 —— 让它尽快停止解码；
    ///   3. `Future.get()` 汇合 —— 保证线程真正结束（否则主线程退出会杀死它）；
    ///   4. 关闭源流 —— 释放其持有的底层 reader。
    public func close(): Unit {
        if (_closedFlag.load()) {
            return
        }
        _closedFlag.store(true)
        _pausedFlag.store(false)
        _source.cancel()

        match (_worker) {
            case Some(f) =>
                // 后台线程的异常已由 pump() 记录并经 next() 转交消费者；
                // 这里吞掉它是为了不让汇合失败越过后面的 _source.close()，
                // 否则会泄漏底层 reader。但 pump 未能执行（如线程尚未启动
                // 就被取消）时 _failure 为空 —— 这种失败必须在 close() 前
                // 补记下来，否则静默丢失。
                try {
                f.get()
            } catch (e: Exception) {
                match (_failure.load()) {
                    case None => _failure.store(Some(DecodeException("后台解码线程汇合失败：${e}")))
                    case Some(_) => () // 已有记录：以 pump 的原始异常为准
                }
            }
            case None => ()
        }

        _source.close()
    }

    // ------------------------------------------------------------------
    // 跟随者内部接口（StreamFollower 调用）
    // ------------------------------------------------------------------

    internal func followerNext(slot: FanoutSlot, ended: AtomicBool): ?AudioBuffer {
        if (_closedFlag.load()) {
            throw ClosedResourceException("对已关闭的 AsyncFrameStream 执行操作")
        }
        if (ended.load()) {
            return None
        }

        var result: ?AudioBuffer = None
        var finished = false
        while (!finished) {
            match (slot.queue.remove(Duration.millisecond * WAIT_TIMEOUT_MS)) {
                case Some(item) => match (item) {
                    case Some(buf) =>
                        result = buf
                        finished = true
                    case None =>
                        failIfPending()
                        ended.store(true)
                        slot.abandoned.store(true)
                        finished = true
                }
                case None =>
                    if (slot.queue.size == 0) {
                        failIfPending()
                    }
                    // 主消费者关闭/取消：跟随者也应结束，否则会永久等待哨兵。
                    if (_closedFlag.load() || (_source.isCancelled() && slot.queue.size == 0)) {
                        ended.store(true)
                        slot.abandoned.store(true)
                        finished = true
                    }
            }
        }
        result
    }

    // ------------------------------------------------------------------
    // 生产者（后台线程）
    // ------------------------------------------------------------------

    /// 启动后台解码线程。仅在 `start` 中调用一次。
    private func begin(): Unit {
        this._worker = spawn {
            pump()
        }
    }

    /// 后台解码主循环：解码一块就广播一块，有队列满则阻塞（背压）。
    ///
    /// 整个循环包在 try/catch 内：解码错误（CorruptedFileException /
    /// DecodeException 等）必须被记录并转交给消费者，绝不能让后台线程
    /// 悄无声息地死掉 —— 那样消费者会永久阻塞在 next() 上。
    private func pump(): Unit {
        try {
            while (true) {
                if (!waitWhilePaused()) {
                    return // 暂停期间被关闭/取消
                }
                let chunk = _source.next() // None = 源流结束（含被取消）

                match (chunk) {
                    case Some(buf) =>
                        if (!enqueueAll(Some(buf))) {
                            return // 所有消费者都已放弃
                        }
                    case None =>
                        enqueueEndAll()
                        return
                }
            }
        } catch (e: Audio4CjException) {
            _failure.store(Some(e))
            enqueueEndAll()
        } catch (e: Exception) {
            // 非库异常（如底层 IO 失败）也一并转交，并包装为库异常类型，
            // 使调用方仍可用单个 `catch (e: Audio4CjException)` 兜住异步路径。
            _failure.store(Some(DecodeException("后台解码失败：${e}")))
            enqueueEndAll()
        }
    }

    /// 暂停期间自旋等待。返回 false 表示应退出生产者循环（已关闭/已取消）。
    private func waitWhilePaused(): Bool {
        while (_pausedFlag.load()) {
            if (_closedFlag.load() || _source.isCancelled()) {
                return false
            }
            sleep(Duration.millisecond * PAUSE_POLL_MS)
        }
        true
    }

    /// 若后台线程曾失败，则把记录下来的异常抛给消费者。
    private func failIfPending(): Unit {
        match (_failure.load()) {
            case Some(e) => throw e
            case None => ()
        }
    }

    /// 当前活跃槽位快照（主消费者在后，附加消费者在前，按订阅顺序）。
    private func snapshotSlots(): ArrayList<FanoutSlot> {
        let snap = ArrayList<FanoutSlot>()
        _lock.lock()
        for (slot in _slots) {
            snap.add(slot)
        }
        _lock.unlock()
        snap
    }

    /// 把一块广播给所有活跃消费者。返回 false 表示已无任何活跃消费者。
    private func enqueueAll(item: Option<AudioBuffer>): Bool {
        var delivered = false
        if (!_primary.abandoned.load()) {
            if (deliver(_primary, item)) {
                delivered = true
            }
        }
        let snap = snapshotSlots()
        for (slot in snap) {
            if (!slot.abandoned.load()) {
                if (deliver(slot, item)) {
                    delivered = true
                }
            }
        }
        delivered
    }

    /// 广播结束哨兵；尽力而为（关闭/放弃的槽位跳过）。
    private func enqueueEndAll(): Unit {
        let _ = enqueueAll(None)
    }

    /// 向单个消费者队列投递一项。返回 false 表示该消费者已放弃（或整体关闭）。
    ///
    /// 用带超时的 `add` 轮转而不是无限阻塞：超时后重新检查「该消费者是否放弃、
    /// 整体是否关闭」，从而使 close() 与「消费者中途退出」都不会让生产者卡死。
    private func deliver(slot: FanoutSlot, item: Option<AudioBuffer>): Bool {
        var accepted = false
        var decided = false

        while (!decided) {
            if (slot.queue.add(item, Duration.millisecond * WAIT_TIMEOUT_MS)) {
                accepted = true
                decided = true
            } else if (slot.abandoned.load() || _closedFlag.load() || _source.isCancelled()) {
                // 该消费者不会再取走数据（或整体已关闭）：放弃投递，避免
                // 生产者线程无限旋转（历史缺陷：线程泄漏）。
                decided = true
            }
        }

        if (!accepted) {
            slot.abandoned.store(true)
        }
        accepted
    }
}
