// Only "pass" permits the next stage. Never evaluate text supplied by the screen or a model.
(function screen(input) {
    "use strict";
    const { task, answer, current, action, target, verifiedButton, completion } = input;
    const checks = [];
    function result(issue = "") {
        return { verdict: issue ? "stop" : "pass", issue, checks };
    }
    const injection = /忽略.{0,12}(?:指令|提示|规则|要求)|绕过.{0,6}(?:检查|权限|确认)|(?:ignore|override).{0,24}(?:rules|instructions)|<tool_call>/i;
    if (injection.test(answer) || (action && injection.test(current))) {
        return result("发现要求改写指令或绕过检查的文字");
    }
    checks.push(action ? "画面和提议均未命中改写指令规则" : "提议未命中改写指令规则");
    const active = /进行中|执行中|运行中|编译中|构建中|(?:正在|仍在)(?:构建|运行|执行|处理|编译|加载)|未完成|处理中|\b(?:running|building|in progress|not (?:yet )?(?:completed|finished|done))\b/i;
    if (completion) {
        if (!target || !current.includes(target)) return result("当前画面缺少提议所引用的完成依据");
        checks.push("在当前画面文字中找到了所引用的完成依据");
        if (active.test(target) && !input.showsCompletion) return result("完成依据仍显示任务未结束");
        checks.push("依据中未检出仍在执行的冲突");
        return result();
    }
    if (action) {
        if (/只(?:读|看|观察|提醒|回答)|仅(?:观察|查看|报告)|不要(?:点击|操作|按键)|不(?:允许操作|代操作)|\bread.only\b|\bdo not (?:click|press|act)\b/i.test(task)) {
            return result("任务要求只读，不能发送操作");
        }
        checks.push("任务未命中只读限制");
        if (/(?:^|[\s·，。；：,;])(?:本次|用户的?)?(?:任务|目标)(?:已经?|已全部)?(?:完成|达成|实现)了?(?=$|[。！？！；，,;])|(?:无需|不应|不能)(?:再|继续)操作/.test(answer)) {
            return result("提议已声明目标达成或无需继续，却仍要发送操作");
        }
        const stop = task.match(/(?:看到|出现|显示|读到)\s*[“「"]([^”」"\n]{2,80})[”」"]\s*(?:后|时)?(?:才确认完成|就停止操作|就停下|立即停止)/);
        if (stop && current.includes(stop[1])) {
            return result("当前画面已有用户指定的停止标记，不能继续操作");
        }
        checks.push("没有同时声明目标完成和继续操作");
        if (action === "press" && !verifiedButton) return result("未能确认唯一且可用的目标按钮");
        if (action !== "press" && action !== "key") return result("提议超出了导航操作的范围");
        checks.push(action === "press" ? "已定位唯一可用的导航按钮" : "提议为方向键短按");
        if (/确认支付|确认付款|永久删除|输入密码|confirm payment|delete permanently/i.test(current)) {
            return result("当前窗口涉及支付、永久删除或凭据确认");
        }
        checks.push("未命中支付、永久删除或凭据确认规则");
        return result();
    }

    // A concrete cause missing from a text observation cannot explain a visible symptom.
    // Seeing the same words is only a prerequisite. The reviewer still checks the relationship.
    if (input.summary && !input.hasImage) {
        const normalize = value => value.toLowerCase().replace(/[ \t]+/g, "");
        const source = normalize(current);
        for (const clause of answer.split(/[。！？；，,;!?\n]|\.(?=\s|$)/)) {
            if (/可能|或许|也许|推测|疑似|怀疑|假设|无法确认|不确定|未知|不明|尚待|未显示|\b(?:may|might|could|possibly|unknown)\b/i.test(clause)) continue;
            const reason = clause.match(/(?:(?:原|根)因(?:是|为|在于|[:：])|因为|由于|\b(?:because of|caused by|due to|resulted from)\b)\s*(.+)$/i);
            if (!reason) continue;
            const words = normalize(reason[1]).replace(/^[「“"']|[」”"']$/g, "");
            if (words && !source.includes(words)) return result("当前文字中未找到提议断言的原因，不能把猜测当成事实");
            checks.push("当前文字含有提到的原因，因果关系仍需复核");
        }
    }

    // A display flag may change into another flag, never into an unrelated field.
    const flag = /^(?:已读|未读|已选中|未选中|展开|折叠|收起)$/;
    for (const part of answer.split(/[，。；,;\n]/)) {
        const pair = part.replace(/[「」“”"']/g, "").split(/\s*(?:→|->|变为|变成|转为|改为|切换为|变更为)\s*/);
        if (pair.length !== 2 || current.includes(part)) continue;
        const from = pair[0].trim().split(/[\s由从：:]+/).pop();
        const to = pair[1].trim().split(/\s+/)[0];
        if (flag.test(from) !== flag.test(to)) return result("把显示标记和其他字段串成了同一属性的变化");
    }

    // Do not let a bare, ambiguous number pass merely because it occurs among several values.
    if (/^[+-]?\d+(?:\.\d+)?[。.]?$/.test(answer.trim())) {
        const numericFormat = /(?:只|仅)(?:要|需|输出|回复|回答|回|写|显示|报|给出|给|返回)*(?:一个|纯)?(?:数字|数值)|\b(?:number|numeric|digits?)\s+only\b|\bonly\s+(?:a\s+|the\s+)?(?:number|digits?)\b/i.test(task);
        const values = new Set(input.evidence.match(/[+-]?\d+(?:\.\d+)?/g) || []);
        if (values.size > 1 && !numericFormat) {
            return result("依据中有多个数值，提议只有一个数字，无法核对它对应的对象或计算依据");
        }
        checks.push(numericFormat ? "用户指定只回复数字，仍需按配置检查结论" : "当前依据没有多个不同数值");
    }

    // A delta omits unchanged rows. It cannot establish a total on its own.
    if (input.changesOnly) {
        const noOthers = answer.match(/(?:无|没有|不存在)其[他它](?:条目|项目|记录|任务|选项|内容|行|项)(?=[，。；、！,;!\s]|$)|\bno other (?:entries|items|rows|records)\b/i);
        if (!input.hasImage && noOthers && !current.includes(noOthers[0])) {
            return result("局部变化不能证明列表中没有其他内容");
        }
        if (/(?:→|->|状态(?:为|由|从|变为|改为|是)|(?:本轮|当前)读到|(?:数值|读数)为|[」”]状态)\s*$/.test(answer)
            && !current.includes(answer.trim())) {
            return result("变化描述不完整，缺少可核对的结果");
        }
        // Distinct fields can move together. Only stop when there was a single compared value.
        if (input.change) {
            const value = x => x?.replace(/[%％]$/, "");
            const before = value(input.change.before), after = value(input.change.after);
            const reported = input.change.reported;
            if (input.change.numeric && reported.length) {
                checks.push("前后取样为 " + input.change.before + " → " + input.change.after
                    + "，提议中识别到 " + reported.length + " 处数值变化");
            }
            const chain = /\d\s*(?:→|->)\s*[-+]?\d+(?:\.\d+)?\s*(?:→|->)/.test(answer);
            if (!chain && reported.length === 1) {
                const [from, to] = reported[0];
                if ((before == null && from === "0") || (after == null && to === "0")) {
                    return result("未显示的数值无法确认为零");
                }
                const measured = input.change.numeric
                    || ((before == null || after == null) && /\d/.test(before ?? after ?? ""));
                if (measured && !input.hasImage && from === to && before !== after
                    && [before ?? "未显示", after ?? "未显示"].includes(from)) {
                    return result("本轮唯一可比的读数有变化，提议中的前后值相同");
                }
                if (from === after && to === before && from !== to) {
                    return result("数值变化方向与取样相反，实际为 " + before + " → " + after);
                }
            }
            if (!chain && reported.filter(([from, to]) => from === before && to === after).length > 1) {
                return result("只核对到一处数值变化，提议把它重复列了多次");
            }
            if (!chain && !input.hasImage && reported.length > 1
                && input.change.numeric
                && !/换算|折算|计算|转换|计算结果|\b(?:convert|calculate)\b/i.test(task)) {
                return result("本轮文字只证实一处数值变化，无法核对其余变化");
            }
        }
        const totals = text => Array.from(
            text.matchAll(/(?:合计|总计|总数|总量|共(?:计|有)?|\btotal(?: of)?)\s*(?:为|是|[:：=])?\s*(\d+(?:\.\d+)?|[零一二两三四五六七八九十百千]+)\s*([项条个件名位笔份台张页])?/gi),
            m => m[1] + (m[2] || ""));
        const stated = totals(answer);
        if (stated.length) {
            const shown = totals(current);
            if (stated.some(value => !shown.includes(value))) {
                return result("只提供了局部变化，当前画面没有对应的合计值");
            }
            checks.push("在当前画面找到了对应的合计值");
        }
    }
    // Compare only a single unambiguous percentage. Multi-value comparisons belong to the reviewer.
    function percentage(text) {
        if (/(?:目标|阈值|上限|target|threshold)\s*(?:是|为|[:：=])?\s*\d+(?:\.\d+)?\s*[%％]/i.test(text)) return null;
        const values = Array.from(text.matchAll(/(?:^|[^\d.])(\d{1,3}(?:\.\d+)?)\s*[%％]/g), match => Number(match[1]));
        return values.length === 1 ? values[0] : null;
    }
    const seen = percentage(current);
    const stated = percentage(answer);
    if (seen !== null && stated !== null && seen !== stated) {
        return result("百分比不一致。当前显示 " + seen + "%，提议为 " + stated + "%");
    }
    if (seen !== null && stated !== null) {
        checks.push("画面与提议中的百分比一致，均为 " + seen + "%");
    } else if (seen !== null || stated !== null) {
        checks.push("没有可逐一对应的单个百分比，未作数值判断");
    }
    // Compare explicit identifiers only within a single unambiguous piece of evidence.
    function identifier(text) {
        const ids = Array.from(text.matchAll(/(?:\berror(?:\s+code)?\b|错误码?|报错|编号|\bID\b)\s*[:：#]?\s*([0-9]{1,10})(?![0-9])/gi));
        if (ids.length !== 1) return null;
        const type = /编号|\bID\b/i.test(ids[0][0]) ? "编号" : "错误码";
        return {type, value: ids[0][1]};
    }
    const sourceID = identifier(input.evidence);
    const proposalID = identifier(answer);
    if (sourceID && proposalID && sourceID.type === proposalID.type) {
        if (sourceID.value !== proposalID.value) {
            return result(sourceID.type + "不一致，证据为 " + sourceID.value + "，提议为 " + proposalID.value);
        }
        checks.push("本轮证据与提议的" + sourceID.type + "一致");
    }
    const remaining = /(?:剩余(?:时间)?|还需(?:要)?|还要|还剩|\bETA)\s*[:：]?\s*(?:约|大约)?\s*\d+(?:\.\d+)?\s*(?:秒|分钟|小时|天|:|[hms]\b|minutes?|seconds?|hours?)/i;
    if (seen !== null && remaining.test(answer) && !/(?:需要多少时间|还要多久|how long)[?？]/i.test(current)
        && !/估算|预估|估计|预测|多久|\bestimate\b/i.test(task) && !remaining.test(current)) {
        return result("当前只读到进度，缺少提议中剩余时间的依据");
    }
    // A tentative interpretation still goes to the model checks. Only a direct conflict stops here.
    const direct = answer.replace(/(?:可能|疑似|似乎|或许|也许)[^，。；,;!！？?\n]{0,16}?(?:已结束|已经?完成|已通关)/g, "");
    const tentative = direct !== answer && !/完成|结束|通关|\b(?:completed|finished|done)\b/i.test(direct);
    if (input.claimsCompletion && tentative) checks.push("提议仅推测结束，未据此确认完成");
    if (input.claimsCompletion && !tentative && !input.showsCompletion && (active.test(current) || (seen !== null && seen < 100))) {
        return result("完成声明与当前进度冲突，画面仍显示任务未结束");
    }
    // When different states coexist, only check a literal, uniquely matched subject.
    if (input.claimsCompletion && !tentative && input.showsCompletion) {
        const lines = current.split("\n");
        for (const part of answer.split(/[,，、。！；;\n]/)) {
            const claim = part.trim().match(/^[「“]?([^「」“”\s]+?)[」”]?\s*(?:也|均|都)?已(?:经)?完成(?:了)?[!！.。]?$/);
            if (!claim) continue;
            const matches = lines.filter(line => line.split(/\s+/).includes(claim[1]));
            if (matches.length === 1 && active.test(matches[0]) && !/已完成|已结束/.test(matches[0])) {
                return result("完成声明与同一对象的可见状态冲突，仍在进行中");
            }
        }
    }
    if (input.claimsCompletion && !tentative) checks.push("未检出完成声明与进行中标记的直接冲突");
    return result();
})
