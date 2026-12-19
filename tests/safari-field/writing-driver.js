globalThis.runSafariWritingFixture = async () => {
  const {key, position, element, trace, traceMessages, timeout} = fixture;
  const panel = (writingAction = {}) => window.webkit.messageHandlers.fixtureNative.postMessage({writingAction});
  const sentence = '审批留成需要重新确认。';
  const single = element('single');
  const multi = element('multi');
  const draft = element('draft');
  const initial = single.value;
  const multiInitial = multi.value;
  const resultText = '普通写作初稿。';
  let field;
  const cases = [];
  const windows = new Set();
  const require = (condition, message) => { if (!condition) throw new Error(message); };
  async function until(check, name) {
    const end = Date.now() + 5000;
    while (Date.now() < end) {
      const result = await check();
      if (result) return result;
      await timeout(35);
    }
    throw new Error(name);
  }
  async function check(name, body) {
    await window.webkit.messageHandlers.fixtureNative.postMessage({fixtureLog: name});
    try { cases.push({name, passed: true, ...await body()}); }
    catch (error) {
      cases.push({name, passed: false, error: String(error)});
      await window.webkit.messageHandlers.fixtureNative.postMessage({fixtureLog: String(error)});
    }
  }
  async function open(element, start, end = start) {
    fixture.focus();
    position(element, start, end);
    if (field !== element) { key('E', true); field = element; }
    await until(() => notesCopilotFieldListener.fieldOwned, 'field has no lease');
    const before = (await panel()).requests.length;
    require(key('U', true).defaultPrevented, 'Safari writing chord did not open');
    const state = await until(async () => {
      const next = await panel();
      return next.phase === 'menu' && next;
    }, 'native writing menu missing');
    if (state.window > 0) windows.add(state.window);
    require(state.safari && state.visible === false, 'not the isolated Safari writing panel');
    require(state.requests.length === before, 'opening crossed the model boundary');
    return state.id;
  }
  async function action(id, values) {
    const state = await panel({id, ...values});
    return state.handled;
  }
  async function review(expected) {
    return until(async () => {
      const state = await panel();
      return state.phase === 'review' && state.result === expected && state;
    }, 'current writing result missing');
  }
  async function apply(id, actionKey, node, expected, original) {
    const boundary = trace.length;
    require(await action(id, {key: actionKey}), 'native result action rejected');
    require(!(await action(id, {key: actionKey})), 'duplicate accepted');
    await until(() => node.value === expected, 'writeback did not reach the original field');
    await until(() => traceMessages.some((row, index) => index > 0 && row.type === 'desktop-receipt') &&
      panel().then((state) => state.phase === 'closed'), 'native write did not settle');
    require(document.execCommand('undo'), 'native undo command refused');
    require(node.value === original, 'one undo did not restore original value');
    const events = trace.slice(boundary);
    require(events.some(({type, trusted}) => type === 'insertText' && trusted), 'native edit event missing');
    require(events.filter(({type, trusted}) => type === 'historyUndo' && trusted).length === 1,
      'native undo event missing or duplicated');
    return {events};
  }
  async function cancelled(id, node, expected) {
    await until(async () => (await panel()).phase === 'closed', 'stale native panel stayed open');
    require(!await action(id, {key: 'r'}), 'closed session accepted the old result');
    require(node.value === expected, 'stale result overwrote the field');
  }

  await check('unauthorized and sensitive fields do not open writing; ordinary Tab stays native', async () => {
    position(single, 2, 2 + sentence.length);
    require(!key('U', true).defaultPrevented, 'ungranted page opened writing');
    await fixture.click();
    position(element('secret'), 0);
    require(!key('E', true).defaultPrevented && !key('U', true).defaultPrevented, 'password was authorized');
    position(single, 2, 2 + sentence.length);
    require(!key('Tab').defaultPrevented, 'ordinary Tab was intercepted');
    require((await panel()).requests.length === 0, 'unauthorized data reached the service');
  });
  await check('selected writing uses the existing quick action and manual edits with exact R', async () => {
    const id = await open(single, 2, 2 + sentence.length);
    require(await action(id, {key: 'r'}), 'rewrite action was not accepted');
    const state = await review(resultText);
    require(state.replace && state.append && state.hint.includes('Safari'), 'wrong result controls');
    const user = state.requests.at(-1).at(-1).content;
    require(user.includes(sentence) && !user.includes('前。') && !user.includes('后。'), 'context boundary was not preserved');
    const edited = '手动修订后的普通结果。';
    require(await action(id, {edit: edited}), 'manual edit was not accepted');
    return apply(id, 'r', single, '前。' + edited + '后。', initial);
  });
  await check('selected I appends after original selection', async () => {
    const id = await open(single, 2, 2 + sentence.length);
    require(await action(id, {instruction: 'custom selection fixture'}), 'selected instruction was not accepted');
    await review(resultText);
    return apply(id, 'i', single, '前。' + sentence + resultText + '后。', initial);
  });
  await check('follow-up includes the edited draft and A appends after original selection', async () => {
    const id = await open(multi, 3, 3 + sentence.length);
    require(await action(id, {key: 'r'}), 'rewrite action was not accepted');
    await review(resultText);
    const edited = '可供追问的手动修改稿。';
    require(await action(id, {edit: edited}), 'manual edit was not accepted');
    require(await action(id, {key: 'f'}), 'follow-up did not open');
    require((await panel()).followUp, 'existing follow-up mode was not selected');
    require(await action(id, {instruction: 'short follow-up'}), 'follow-up was not accepted');
    const state = await review('追问后的第二稿。');
    require(state.requests.at(-1).at(-2).content === edited, 'follow-up lost current edits');
    return apply(id, 'a', multi, '前。\n' + sentence + '追问后的第二稿。\n后。', multiInitial);
  });
  await check('caret drafting sends only the instruction and I supports multiline insertion', async () => {
    const id = await open(multi, 3);
    require(await action(id, {instruction: 'standalone fixture'}), 'standalone instruction rejected');
    const result = '从光标起草。\n第二行。';
    const state = await review(result);
    require(state.standalone && state.insert && !state.append && !state.replace, 'invalid empty-selection actions');
    const request = state.requests.at(-1);
    require(request.length === 1 && request[0].role === 'user' && request[0].content === 'standalone fixture',
      'standalone request serialized page content');
    return apply(id, 'i', multi, '前。\n' + result + sentence + '\n后。', multiInitial);
  });
  await check('empty single-line input supports drafting and native undo', async () => {
    const id = await open(draft, 0);
    require(await action(id, {instruction: 'empty input fixture'}), 'empty input instruction rejected');
    await review(resultText);
    return apply(id, 'i', draft, resultText, '');
  });
  await check('new selection, including reselecting the original range, cancels writing', async () => {
    const id = await open(single, 2, 2 + sentence.length);
    require(await action(id, {key: 'r'}), 'rewrite action rejected');
    await review(resultText);
    single.setSelectionRange(3, 9);
    await timeout(200);
    single.setSelectionRange(2, 2 + sentence.length);
    await cancelled(id, single, initial);
  });
  await check('different tabs and windows cancel the original session', async () => {
    for (const change of [() => fixture.switchTab(18), () => fixture.switchWindow(9)]) {
      const id = await open(single, 2, 2 + sentence.length);
      require(await action(id, {key: 'r'}), 'rewrite action rejected');
      await review(resultText);
      change();
      await cancelled(id, single, initial);
      fixture.switchTab(17);
      fixture.switchWindow(8);
    }
  });
  await check('changed text rejects a late response and composition rejects new writing', async () => {
    const id = await open(single, 2, 2 + sentence.length);
    const count = (await panel()).requests.length;
    require(await action(id, {instruction: 'delayed fixture reply'}), 'delayed instruction rejected');
    await until(async () => (await panel()).requests.length > count, 'late request did not start');
    single.value = '已被站点改写。';
    await cancelled(id, single, '已被站点改写。');
    await timeout(950);
    require((await panel()).phase === 'closed' && single.value === '已被站点改写。', 'late reply restored old source');
    single.value = initial;
    fixture.focus();
    position(single, 2);
    window.dispatchEvent(new CompositionEvent('compositionstart'));
    require(!key('U', true).defaultPrevented, 'IME opened writing');
    window.dispatchEvent(new CompositionEvent('compositionend'));
  });
  await check('same-document history change and permission revocation close results', async () => {
    const original = await open(single, 2, 2 + sentence.length);
    require(await action(original, {key: 'r'}), 'rewrite action rejected');
    await review(resultText);
    history.replaceState({page: 'changed'}, '', location.href);
    await cancelled(original, single, initial);
    if (window.navigation) { await fixture.click(); await fixture.click(); field = null; }
    const revoked = await open(single, 2, 2 + sentence.length);
    require(await action(revoked, {key: 'r'}), 'rewrite action rejected');
    await review(resultText);
    fixture.removePermission();
    await cancelled(revoked, single, initial);
    fixture.focus();
    require(!key('U', true).defaultPrevented, 'removed grant still intercepted writing');
  });
  cases.push({name: 'native AppKit isolation', passed: windows.size > 0,
    windows: [...windows], navigationAPI: !!window.navigation, checkVisibility: !!Element.prototype.checkVisibility});
  return cases;
};
