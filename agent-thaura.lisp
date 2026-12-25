;;;; agent-thaura.lisp — a recursive agent loop in Common Lisp
;;;;
;;;; The agent's only tool is EVAL. Homoiconicity does the rest:
;;;; the model writes Lisp, the loop runs it, the result flows back.
;;;;
;;;; Usage:
;;;;   export KEYPROXY_URL=http://keyproxy:8080   ; see keyproxy/, run.sh
;;;;   sbcl --load agent-thaura.lisp --eval '(thaura:run "What is the 30th Fibonacci number? Compute it.")'
;;;;
;;;; Memory: the full conversation persists to memory-thaura.json between runs.
;;;;   (thaura:run "My name is Jamie.")
;;;;   ...later, in a fresh process...
;;;;   (thaura:run "What is my name?")   ; => it remembers
;;;;   (thaura:forget)                   ; wipe the slate

(defpackage :agent-thaura
  (:use :cl :utils :http-utils :openai-utils :common)
  (:export #:run #:use #:forget #:model #:*models* #:llm #:usage)
  (:nicknames :th :thaura))

(in-package :agent-thaura)

(defparameter *endpoint* (proxy-url "thaura/v1/chat/completions"))
(defparameter *model* "thaura")

(defparameter *models* nil)

(defparameter *turn-usage* nil
  "The token usage of the last turn, summed over all its model calls with
ADD-USAGE, kept so USAGE can show what the turn cost. NIL until a turn has
run.")

(defparameter *session-usage* nil
  "The token usage of every turn since this agent was loaded, summed.")

(defparameter *input-usd-per-million-tokens* 0.50
  "Thaura's API price for input tokens, from thaura.ai/api-platform
(2026-12-25). No discount is documented for cached input.")

(defparameter *rate-limit* nil
  "What the last reply said of this key's rate limit, a plist of :LIMIT,
:REMAINING (requests a minute) and :RESET (seconds until the minute
restarts), any of them NIL when absent. NIL until a call is made.")

(defparameter *rate-limit-warning-threshold* 10
  "Show the requests left in a turn's footer once they are this few or fewer.")

(defparameter *rate-limit-retries* 3
  "How many times a call refused for its rate limit (429) or by an overloaded
server (503) is retried, after the wait the reply asks for, before the
error is let through.")

(defparameter *default-retry-wait* 10
  "Seconds to wait before a retry when the refusal gives no Retry-After.")

(defparameter *output-usd-per-million-tokens* 2.00
  "Thaura's API price for output tokens, from thaura.ai/api-platform
(2026-12-25). The model's hidden thinking is not billed.")

(defconstant MEMORY-FILE "/agent/data/memory-thaura.json")

;;; --- the tool: a Lisp REPL ---------------------------------------------

(defparameter *tools*
  (vector
   (obj "type" "function"
        "function"
        (obj "name" (lisp-eval-tool-name)
             "description" (lisp-eval-tool-description)
             "parameters" (lisp-eval-tool-parameters)))))

;;; --- rate limit ------------------------------------------------------------
;;; Thaura allows 60 requests a minute per key, chat and transcription
;;; together, and an agent loop makes one per tool round. Each reply says
;;; how many are left; a refused call says how long to wait.

(defun header-seconds (headers name)
  "The whole number of seconds at the start of header NAME, as in \"42\" or
\"42s\", or NIL when the header is absent or starts otherwise."
  (let ((value (and headers (gethash name headers))))
    (and (stringp value) (parse-integer value :junk-allowed t))))

(defun record-rate-limit (headers)
  (setf *rate-limit*
        (list :limit (header-seconds headers "x-ratelimit-limit-requests")
              :remaining (header-seconds headers "x-ratelimit-remaining-requests")
              :reset (header-seconds headers "x-ratelimit-reset-requests"))))

(defun retryable-refusal-p (condition)
  "True when CONDITION is a refusal worth retrying: 429 for the rate limit,
503 for an overloaded server. A 402 (balance too low) is not."
  (member (dex:response-status condition) '(429 503)))

(defun wait-before-retry (condition attempt)
  "Sleep as long as CONDITION's Retry-After asks, saying so on the terminal."
  (let ((seconds (or (header-seconds (dex:response-headers condition) "retry-after")
                     *default-retry-wait*)))
    (format t "~&~a~%"
            (grey (format nil "Thaura refused the call (~a~:[~;, rate limit~]): waiting ~a s, retry ~a of ~a"
                          (dex:response-status condition)
                          (= 429 (dex:response-status condition))
                          seconds attempt *rate-limit-retries*)))
    (sleep seconds)))

(defun format-rate-limit (&key always)
  "The requests left this minute as one line, or NIL when unknown -- and,
unless ALWAYS, when more than *RATE-LIMIT-WARNING-THRESHOLD* are left."
  (destructuring-bind (&key limit remaining reset) *rate-limit*
    (when (and remaining (or always (<= remaining *rate-limit-warning-threshold*)))
      (format nil "Rate limit: ~a~@[ of ~a~] requests left this minute~@[, resets in ~a s~]"
              remaining limit reset))))

;;; --- talking to the model ----------------------------------------------

(defun post-chat-completion (messages)
  "POST MESSAGES to Thaura; return the parsed reply and its headers."
  (http-post-json
   *endpoint*
   '(("content-type" . "application/json"))
   (obj "model" *model*
        "messages" (coerce (cons (obj "role" "system" "content" system-prompt)
                                 messages)
                           'vector)
        "tools" *tools*)
   ;; Thaura always thinks before it answers, so a reply can take minutes:
   ;; wait as long as keyproxy's own proxy_read_timeout.
   :read-timeout 300000))

(defun call-model (messages &optional (attempt 1))
  "Thaura's reply to MESSAGES, retried after the wait it asks for when it
refuses the call for the rate limit or an overload, so a long tool loop
slows down instead of losing its turn. Records the rate limit it reports."
  (multiple-value-bind (response headers)
      (handler-case (post-chat-completion messages)
        (dex:http-request-failed (condition)
          (unless (and (retryable-refusal-p condition)
                       (<= attempt *rate-limit-retries*))
            (error condition))
          (wait-before-retry condition attempt)
          (return-from call-model (call-model messages (1+ attempt)))))
    (record-rate-limit headers)
    response))

;;; --- token usage and cost -----------------------------------------------
;;; Thaura's balance can only be read in its web app, but each reply reports
;;; its exact token counts and the prices are published, so what a turn and
;;; a session cost is computed here.

(defun token-count (usage key)
  "USAGE's count under KEY, 0 when absent."
  (let ((value (and usage (gethash key usage))))
    (if (numberp value) value 0)))

(defun record-usage (usage)
  "Add one model call's USAGE to the current turn and to the session."
  (setf *turn-usage* (add-usage *turn-usage* usage)
        *session-usage* (add-usage *session-usage* usage)))

(defun usage-cost (usage)
  "What USAGE's tokens cost in US dollars, at Thaura's published prices."
  (/ (+ (* (token-count usage "prompt_tokens") *input-usd-per-million-tokens*)
        (* (token-count usage "completion_tokens") *output-usd-per-million-tokens*))
     1000000))

(defun format-usage-cost (usage label)
  "USAGE's tokens and cost as one line ending with LABEL, or NIL without usage."
  (let ((tokens (format-usage-tokens usage)))
    (when tokens
      (format nil "~a, $~,4f ~a" tokens (usage-cost usage) label))))

;;; --- the loop itself ----------------------------------------------------
;;; An agent is a recursive function over a growing list of messages.
;;; Base case: the model answers in words. Recursive case: it asks
;;; for tools, we run them, and recur with the enriched history.

(defun agent-loop (messages)
  "Returns the complete message history, final answer included."
  (let* ((response (call-model messages))
         (message (ref response "choices" 0 "message"))
         (tool-calls (gethash "tool_calls" message)))
    (record-usage (gethash "usage" response))
    (if (and tool-calls (not (eq tool-calls :null)) (plusp (length tool-calls)))
        (agent-loop (append messages
                            (list message)
                            (map 'list #'execute tool-calls)))
        (append messages (list message)))))

;;; --- entry point ------------------------------------------------------------

(defun use () nil)


(defun run (prompt)
  (use)
  (set-status status-thinking)
  (setf *turn-usage* nil)
  (let ((history
         (with-timing ((recorded-agent-name))
          (remember
           (agent-loop
            (append (recall) (list (obj "role" "user" "content" prompt))))))))
    (print-answer (message-text (car (last history))))
    (print-run-footer *model*
                      (format-usage-cost *turn-usage* "this turn")
                      (format-rate-limit))
    (set-status status-ok)))

(defun use ()
  (setf *current-run-fn* #'run
		*current-model* *model*
		*memory-file* (pathname MEMORY-FILE)
		*system-message* '())
  (remember-agent "AGENT-THAURA")
  (set-status STATUS-OK)
  *model*)

(defun forget ()
  (forget-mem MEMORY-FILE))

(defun list-models ()
  (unless *models*
    (setf *models*
            (gethash "data"
                     (http-get-json (proxy-url "thaura/v1/models")
                                    :headers '(("content-type" . "application/json")))))))

(defun model (&optional num)
  "List this agent's models, numbered, marking the one in use, or --
with NUM -- switch to model number NUM. One entry point, like EFFORT."
  (list-models)
  (when num
    (setf *model* (model-id *models* num))
    (use))
  (print-model-ids *models* :current *model*)
  *model*)

(defun llm ()
  (list-models)
  (loop for p across *models*
		for index from 1
		do
		   (maphash (lambda (k v)
					  (format t "~&~a~a: ~a~%"
							  (if (string-equal k "id") (format nil "[~a] " index) "")
							  k v))
					p)
		   (format t "~&__________~%")))

(defun usage (&optional date)
  "Report what the last turn and this session cost: tokens and US dollars,
computed from the replies' token counts and Thaura's published prices,
then the requests left this minute as the last reply reported. Thaura exposes no balance or usage endpoint for an API key, only its
Settings -> API keys page. DATE is accepted so (usage) is uniform across
agents and ignored."
  (declare (ignore date))
  (let ((turn (format-usage-cost *turn-usage* "last turn"))
        (session (format-usage-cost *session-usage* "this session")))
    (if (or turn session)
        (format t "~&~@[~a~%~]~@[~a~%~]" turn session)
        (format t "~&No model call yet.~%"))
    (format t "~@[~a~%~]" (format-rate-limit :always t)))
  (format t "~&(Balance: Settings -> API keys on thaura.ai; Thaura exposes none over the API.)~%")
  (values))
