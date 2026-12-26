package io.github.ccch1mneyyy.dsh_app.phone.background

import android.graphics.Rect
import android.os.Build
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import io.github.ccch1mneyyy.dsh_app.phone.SensitiveWords
import io.github.ccch1mneyyy.dsh_app.phone.a11y.PhoneA11yService

/**
 * Fallback virtual-display tree reader using the app's already-enabled public
 * [PhoneA11yService.getWindowsOnAllDisplays] API (API 30+), used only when the
 * privileged UiAutomation reflection path returns no elements on OEM ROMs.
 */
internal object BackgroundA11yFallback {
    private const val MAX_NODES = 120
    private const val MAX_DEPTH = 20

    data class Result(val elements: List<Element>, val diag: String)

    fun read(displayId: Int, targetPkg: String, markNew: Boolean, previousLabels: Set<String>): Result {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return Result(emptyList(), "a11y=api<30")
        if (displayId <= 0) return Result(emptyList(), "a11y=badDisplay($displayId)")
        val service = PhoneA11yService.instance ?: return Result(emptyList(), "a11y=off")
        val all = try {
            service.windowsOnAllDisplays
        } catch (e: Throwable) {
            return Result(emptyList(), "a11y=err:${e.javaClass.simpleName}:${e.message?.take(60) ?: ""}")
        }
        val displayWindows = all.get(displayId).orEmpty()
        if (displayWindows.isEmpty()) {
            val keys = buildString {
                for (i in 0 until all.size()) {
                    if (i > 0) append(',')
                    append(all.keyAt(i)).append(':').append(all.valueAt(i).size)
                }
            }
            return Result(emptyList(), "a11y=noWin(d=$displayId,all=[$keys])")
        }
        val appWindows = displayWindows.filter { it.type == AccessibilityWindowInfo.TYPE_APPLICATION }
        val candidates = if (appWindows.isNotEmpty()) appWindows else displayWindows
        val targetWin = candidates.firstOrNull { w ->
            runCatching { w.root?.packageName?.toString() == targetPkg }.getOrDefault(false)
        } ?: candidates.firstOrNull()
        val root = try { targetWin?.root } catch (_: Throwable) { null }
            ?: return Result(emptyList(), "a11y=noRoot(d=$displayId,win=${displayWindows.size})")
        val winBounds = Rect().also { runCatching { targetWin?.getBoundsInScreen(it) } }
        val height = winBounds.height().coerceAtLeast(1)
        val out = ArrayList<Element>()
        walk(root, 0, winBounds.top, height, targetPkg, markNew, previousLabels, out)
        return Result(out, "a11y=ok(d=$displayId,n=${out.size},win=${displayWindows.size})")
    }

    private fun walk(
        node: AccessibilityNodeInfo?,
        depth: Int,
        topOffset: Int,
        screenHeight: Int,
        pkg: String,
        markNew: Boolean,
        previousLabels: Set<String>,
        out: MutableList<Element>,
    ) {
        if (node == null || depth > MAX_DEPTH || out.size >= MAX_NODES) return
        val visible = runCatching { node.isVisibleToUser }.getOrDefault(true)
        if (!visible) return
        val isPassword = runCatching { node.isPassword }.getOrDefault(false)
        val isEditable = runCatching { node.isEditable }.getOrDefault(false)
        val isScrollable = runCatching { node.isScrollable }.getOrDefault(false)
        val isClickable = runCatching { node.isClickable }.getOrDefault(false)
        val rawText = if (isPassword) "" else (node.text?.toString() ?: node.contentDescription?.toString() ?: "")
            .replace(Regex("\\s+"), " ").trim().take(160)
        val className = node.className?.toString().orEmpty()
        val shouldEmit = rawText.isNotEmpty() || isEditable || isPassword || isScrollable ||
            (isClickable && className.contains("Button"))
        if (shouldEmit) {
            val rect = Rect().also { runCatching { node.getBoundsInScreen(it) } }
            val cy = rect.centerY() - topOffset
            val region = when {
                cy < screenHeight * 0.14 -> Region.TOP
                cy > screenHeight * 0.86 -> Region.BOTTOM
                else -> Region.MIDDLE
            }
            val role = when {
                isPassword -> "输入框"
                isEditable -> "输入框"
                isScrollable -> "列表"
                className.contains("Switch") -> "开关"
                className.contains("CheckBox") -> "勾选框"
                className.contains("Button") || isClickable -> "按钮"
                className.contains("Image") -> "图片"
                else -> "文本"
            }
            val states = ArrayList<String>()
            if (isPassword) states.add("密码·不可代填")
            if (runCatching { node.isSelected }.getOrDefault(false)) states.add("已选")
            if (runCatching { node.isChecked }.getOrDefault(false)) states.add("已勾选")
            if (isScrollable) states.add("可滑动")
            out.add(
                Element(
                    id = out.size + 1,
                    role = role,
                    label = if (isPassword) "" else rawText,
                    region = region,
                    indent = (depth / 3).coerceAtMost(3),
                    states = states,
                    sensitive = rawText.isNotEmpty() && SensitiveWords.confirmHit(rawText, null) != null,
                    isNew = markNew && rawText.isNotEmpty() && rawText !in previousLabels,
                    packageName = pkg,
                    isPassword = isPassword,
                    isSecretField = isPassword,
                    isEditable = isEditable,
                    viewId = runCatching { node.viewIdResourceName }.getOrNull(),
                    isScrollable = isScrollable,
                    bounds = ElementBounds(rect.left, rect.top, rect.right, rect.bottom),
                    nativeClassName = className,
                ),
            )
        }
        val count = runCatching { node.childCount }.getOrDefault(0)
        for (i in 0 until count) {
            if (out.size >= MAX_NODES) break
            walk(runCatching { node.getChild(i) }.getOrNull(), depth + 1, topOffset, screenHeight, pkg, markNew, previousLabels, out)
        }
    }
}
