module View.Problem exposing (pose, retry)

import Action exposing (Action(..))
import Core.ErrorPose as ErrorPose exposing (ErrorPose)
import Core.Problem exposing (Problem)
import Element exposing (Element)
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Ringo as Ringo


{-| A failed page load, with a button that loads it again.
-}
retry : Env -> Problem -> Element (Action event)
retry env problem =
    Feedback.errorRetry env.theme
        env.language
        env.device
        { message = problem.message
        , pose = pose problem.pose
        , title = problem.title
        , onRetry = Retry
        }


pose : ErrorPose -> Ringo.Pose
pose errorPose =
    case errorPose of
        ErrorPose.Unreachable ->
            Ringo.Unreachable

        ErrorPose.RateLimited ->
            Ringo.RateLimited

        ErrorPose.ServerError ->
            Ringo.ServerError

        ErrorPose.NotFound ->
            Ringo.NotFound

        ErrorPose.Forbidden ->
            Ringo.Forbidden

        ErrorPose.Maintenance ->
            Ringo.Maintenance
