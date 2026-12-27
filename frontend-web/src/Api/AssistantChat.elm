module Api.AssistantChat exposing (cancelReply, getStatus, requestReply)

import Api.Client as Client
import Data.AssistantChat as AssistantChat
import File
import Http
import Json.Decode as Decode
import Json.Encode as Encode
import Url.Builder as Builder


tracker : String
tracker =
    "assistant-chat"


{-| Longer than the server's own limit and a slow photo upload together, so this
only catches a lost connection.
-}
timeoutMillis : Int
timeoutMillis =
    180000


getStatus : (Result Client.ApiError AssistantChat.AssistantStatus -> msg) -> Cmd msg
getStatus toMsg =
    Client.get (Builder.absolute [ "api", "ai", "status" ] []) AssistantChat.statusDecoder toMsg


requestReply :
    AssistantChat.ChatRequest
    -> (Result Client.ApiError AssistantChat.ChatReply -> msg)
    -> Cmd msg
requestReply request toMsg =
    Client.postMultipartTracked { tracker = tracker, timeoutMillis = timeoutMillis }
        (Builder.absolute [ "api", "ai", "chat" ] [])
        (Http.stringPart "request" (Encode.encode 0 (AssistantChat.requestEncoder request))
            :: List.filterMap
                (\photo ->
                    Decode.decodeValue File.decoder photo.file
                        |> Result.toMaybe
                        |> Maybe.map (Http.filePart "photos")
                )
                request.photos
        )
        AssistantChat.replyDecoder
        toMsg


cancelReply : Cmd msg
cancelReply =
    Http.cancel tracker
