local session = require("ipynb-peek.session")

describe("session state machine", function()
  before_each(function()
    session._reset()
  end)

  it("walks idle -> starting -> active -> idle", function()
    local sess = session.begin(7)
    assert.are.equal("starting", sess.state)
    assert.is_false(sess:is_active())

    assert.is_true(sess:activate())
    assert.is_true(sess:is_active())
    assert.are.equal(7, sess.bufnr)

    assert.are.equal(7, sess:finish())
    assert.are.equal("idle", sess.state)
    assert.is_nil(session.get(7))
  end)

  it("refuses a second session and says why", function()
    session.begin(1)
    local sess, reason = session.begin(1)
    assert.is_nil(sess)
    assert.are.equal("same-buffer", reason)

    local other, other_reason = session.begin(2)
    assert.is_nil(other)
    assert.are.equal("other-buffer", other_reason)
  end)

  it("hands out a fresh id per session and drops stale ones", function()
    local first = session.begin(1)
    first:finish()
    local second = session.begin(1)

    assert.are_not.equal(first.id, second.id)
    assert.is_false(first:is_current())
    assert.is_false(first:activate())
    assert.is_true(second:activate())
  end)

  it("records the failure reason and still finishes cleanly", function()
    local sess = session.begin(3)
    assert.is_true(sess:fail("boom"))
    assert.are.equal("error", sess.state)
    assert.are.equal("boom", sess.error)
    assert.is_false(sess:is_active())

    assert.are.equal(3, sess:finish())
    assert.are.equal("idle", sess.state)
    assert.are.equal("boom", sess.error)
  end)

  it("ignores a failure reported for a stale session", function()
    local old = session.begin(1)
    old:finish()
    local new = session.begin(1)

    assert.is_false(old:fail("late"))
    assert.are.equal("starting", new.state)
  end)

  it("finish on an idle session is a no-op", function()
    local sess = session.begin(1)
    sess:finish()
    assert.is_nil(sess:finish())
    assert.are.equal("idle", sess.state)
  end)
end)

describe("sessions per notebook", function()
  before_each(function()
    session._reset()
    session.per_notebook = true
  end)

  after_each(function()
    session.per_notebook = false
  end)

  it("keeps one independent session per buffer", function()
    local a = session.begin(1)
    local b = session.begin(2)
    assert.are.same({ a, b }, session.list())
    assert.are_not.equal(a.runtime, b.runtime)

    a.runtime:set_cell({ index = 0, status = "idle", has_error = true })
    assert.is_true(session.runtime_of(1):has_error(0))
    assert.is_false(session.runtime_of(2):has_error(0))

    assert.is_true(b:activate())
    a:finish()
    assert.is_true(b:is_active())
    assert.are.same({ b }, session.list())
  end)

  it("hands out the lowest free slot", function()
    local a = session.begin(1)
    local b = session.begin(2)
    local c = session.begin(3)
    assert.are.same({ 1, 2, 3 }, { a.slot, b.slot, c.slot })
    b:finish()
    assert.are.equal(2, session.begin(4).slot)
  end)
end)
