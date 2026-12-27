module Api.AssistantChat exposing (cancelReply, requestReply)

import Api.Client as Client
import Data.AssistantChat as AssistantChat
import Http
import Url.Builder as Builder


tracker : String
tracker =
    "assistant-chat"


{-| The server gives up after 90 seconds, so this only catches a lost connection.
-}
timeoutMillis : Int
timeoutMillis =
    110000


requestReply :
    AssistantChat.ChatRequest
    -> (Result Client.ApiError AssistantChat.ChatReply -> msg)
    -> Cmd msg
requestReply request toMsg =
    Client.postTracked { tracker = tracker, timeoutMillis = timeoutMillis }
        (Builder.absolute [ "api", "ai", "chat" ] [])
        (AssistantChat.requestEncoder request)
        AssistantChat.replyDecoder
        toMsg


cancelReply : Cmd msg
cancelReply =
    Http.cancel tracker
