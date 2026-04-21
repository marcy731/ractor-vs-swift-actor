# Benchmark Results
# ─────────────────────────────────────────────────────
# Environment:
#   Ruby:  4.1.0dev (2026-04-21 master 9dd446f18e) +PRISM
#   CPU:   Apple M4 Max (16 cores)
#   OS:    macOS (Darwin 25.4.0 arm64)
#
# Results:
#   === Demo 1: 基本操作 ===
#   Initial balance: 1000
#   After deposit 500: 1500
#   After withdraw 300: 1200
#
#   === Demo 2: 並行引き出し（残高1000から800を2回） ===
#     Worker 0: ok, balance=200
#     Worker 1: insufficient, balance=200   ← 正しく拒否（状態は安全）
#
#   === Demo 3: 100並行 deposit（各+10、初期残高1000） ===
#     Final balance: 2000 (expected: 2000)
#     Consistent: true
# ─────────────────────────────────────────────────────

# --- Bank Account (Ractor + Port) ---

def run_bank_account
  setup_port = Ractor::Port.new

  Ractor.new(setup_port) do |setup|
    request_port = Ractor::Port.new
    setup << request_port

    balance = 1000

    loop do
      case request_port.receive
      in [:deposit, amount, reply_port]
        balance += amount
        reply_port << [:ok, balance]
      in [:withdraw, amount, reply_port]
        if balance >= amount
          sleep(0.01)  # 擬似的な I/O（ログ書き込み等）
          balance -= amount
          reply_port << [:ok, balance]
        else
          reply_port << [:insufficient, balance]
        end
      in [:balance, reply_port]
        reply_port << balance
      in [:quit]
        break
      end
    end
  end

  setup_port.receive
end

# --- Demo 1: 基本操作 ---

def demo1
  puts "=== Demo 1: 基本操作 ==="
  port = run_bank_account

  reply = Ractor::Port.new
  port << [:balance, reply]
  puts "Initial balance: #{reply.receive}"

  port << [:deposit, 500, reply]
  _, bal = reply.receive
  puts "After deposit 500: #{bal}"

  port << [:withdraw, 300, reply]
  _, bal = reply.receive
  puts "After withdraw 300: #{bal}"

  port << [:quit]
  puts
end

# --- Demo 2: リエントランシー安全性の実証 ---

def demo2
  puts "=== Demo 2: 並行引き出し（残高1000から800を2回） ==="
  port = run_bank_account

  results_port = Ractor::Port.new

  2.times do |i|
    Ractor.new(port, results_port, i) do |req_port, res_port, id|
      rep = Ractor::Port.new
      req_port << [:withdraw, 800, rep]
      status, balance = rep.receive
      res_port << [id, status, balance]
    end
  end

  2.times do
    id, status, balance = results_port.receive
    puts "  Worker #{id}: #{status}, balance=#{balance}"
  end

  port << [:quit]
  puts
end

# --- Demo 3: 大量並行アクセス ---

def demo3
  puts "=== Demo 3: 100並行 deposit（各+10、初期残高1000） ==="
  port = run_bank_account

  done_port = Ractor::Port.new
  100.times do |i|
    Ractor.new(port, done_port, i) do |req_port, done, _|
      rep = Ractor::Port.new
      req_port << [:deposit, 10, rep]
      rep.receive
      done << :ok
    end
  end

  100.times { done_port.receive }

  rep = Ractor::Port.new
  port << [:balance, rep]
  final = rep.receive
  puts "  Final balance: #{final} (expected: 2000)"
  puts "  Consistent: #{final == 2000}"

  port << [:quit]
end

demo1
demo2
demo3
